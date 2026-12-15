#if !KELPIE_WEBKIT_ONLY
@_implementationOnly import KelpieChromium
#endif
#if !KELPIE_WEBKIT_ONLY
import AppKit

/// Chromium-based renderer conforming to RendererEngine.
/// Wraps CEFBridge (Obj-C++) and bridges callbacks to async/await.
@MainActor
final class CEFRenderer: RendererEngine {
    final class CEFHostView: NSView {
        var onBoundsReady: (() -> Void)?
        var onBecomeVisible: (() -> Void)?
        var onBecomeHidden: (() -> Void)?

        override var isHidden: Bool {
            didSet {
                guard isHidden != oldValue else { return }
                if isHidden { onBecomeHidden?() } else { onBecomeVisible?() }
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            notifyIfReady()
        }

        override func layout() {
            super.layout()
            notifyIfReady()
        }

        private func notifyIfReady() {
            guard window != nil else { return }
            guard bounds.width > 0, bounds.height > 0 else { return }
            onBoundsReady?()
        }
    }

    let engineName = "chromium"
    let connectionTabID: String

    private static var cefInitialized = false
    private static var messageLoopTimer: Timer?

    var bridge: CEFBridge?
    let containerView: CEFHostView
    private var pendingURL: URL?
    private var isActive = false
    private var isRetired = false
    private var documentNavigationStart = Date()
    private var capturedDocumentResponseURL: String?
    private var surfaceRefreshTask: Task<Void, Never>?
    private(set) var currentURL: URL?
    private(set) var currentTitle: String = ""
    var isLoading: Bool { pendingURL != nil || documentLoading }
    private var documentLoading = false
    private(set) var canGoBack: Bool = false
    private(set) var canGoForward: Bool = false
    private(set) var estimatedProgress: Double = 0.0
    private(set) var certificateWarning: CertificateWarning?
    var partition: String?
    var lastNavigationError: String? { bridge?.lastNavigationError() }
    private var lastRequestedURL: URL?

    var onStateChange: (() -> Void)?
    var onScriptMessage: ((_ name: String, _ body: [String: Any]) -> Void)?
    /// The page opened a new-window link that belongs in a tab.
    var onOpenTab: ((URL) -> Void)?
    let dialogState = DialogState()

    /// Initialize CEF on a clean run loop iteration. Must be called before
    /// creating any CEFRenderer instance during a live renderer switch.
    /// Safe to call multiple times — only the first call initializes.
    static func ensureCEFInitialized() {
        guard !cefInitialized else { return }
        let ok = CEFBridge.initializeCEF(userAgent: BrowserUserAgent.activeOverride)
        cefInitialized = ok
        if ok {
            messageLoopTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { _ in
                CEFBridge.doMessageLoopWork()
            }
        } else {
            NSLog("[CEFRenderer] CEF initialization failed")
        }
    }

    deinit {
        MainActor.assumeIsolated { retire() }
    }

    init(tabID: UUID = UUID(), partition: String? = nil) {
        connectionTabID = tabID.uuidString
        self.partition = partition
        Self.ensureCEFInitialized()

        containerView = CEFHostView(frame: NSRect(x: 0, y: 0, width: 1280, height: 800))
        containerView.wantsLayer = true
        containerView.isHidden = true
        containerView.onBoundsReady = { [weak self] in
            Task { @MainActor in
                self?.prepareAttachedSurface()
            }
        }
        containerView.onBecomeVisible = { [weak self] in
            Task { @MainActor in
                guard let self, self.surfaceReady else { return }
                self.bridge?.setHidden(false)
                self.scheduleSurfaceRefresh()
                self.prepareAttachedSurface()
            }
        }
        containerView.onBecomeHidden = { [weak self] in self?.bridge?.setHidden(true) }
    }

    private var surfaceReady: Bool {
        isActive && !isRetired && containerView.window != nil &&
            !containerView.isHiddenOrHasHiddenAncestor && !containerView.bounds.isEmpty
    }

    func attachInBackground(to host: NSView) {
        guard containerView.superview == nil else { return }
        let frame = host.bounds.isEmpty ? NSRect(x: 0, y: 0, width: 1280, height: 800) : host.bounds
        containerView.frame = frame
        containerView.autoresizingMask = [.width, .height]
        host.addSubview(containerView, positioned: .below, relativeTo: nil)
        prepareAttachedSurface()
    }

    private func prepareAttachedSurface() {
        guard Self.cefInitialized, !isRetired, containerView.window != nil, !containerView.bounds.isEmpty else { return }
        if bridge == nil {
            let hidden = !surfaceReady
            guard let bridge = CEFBridge(
                parentView: containerView,
                url: "about:blank",
                identifier: connectionTabID,
                initiallyHidden: hidden,
                partition: partition
            ) else { return }
            configureBridge(bridge)
            self.bridge = bridge
            bridge.setHidden(hidden)
            if !hidden { scheduleSurfaceRefresh() }
        }
        bridge?.resize(to: containerView.bounds.size)
        guard let url = pendingURL else { return }
        pendingURL = nil
        bridge?.loadURL(url.absoluteString)
    }

    func retire() {
        guard !isRetired else { return }
        isRetired = true
        certificateWarning = nil
        willDeactivate()
        pendingURL = nil
        onStateChange = nil
        onScriptMessage = nil
        onOpenTab = nil
        let view = containerView
        view.isHidden = true
        guard let bridge else {
            view.removeFromSuperview()
            return
        }
        self.bridge = nil
        bridge.retireEmbeddedBrowser { view.removeFromSuperview() }
    }

    private func configureBridge(_ bridge: CEFBridge) {
        bridge.onStateChange = { [weak self] in
            Task { @MainActor in
                self?.syncState()
            }
        }

        bridge.onConsoleMessage = { [weak self] message in
            Task { @MainActor in
                guard let self else { return }
                let body = message as? [String: Any] ?? [:]
                BrowserDiagnostics.forTarget(self).recordConsole(body)
                self.onScriptMessage?("kelpieConsole", body)
            }
        }

        bridge.onMicrophoneRequest = { [weak bridge] origin, stillCurrent, resolve in
            guard let site = MacMicrophonePermission.origin(for: URL(string: origin)) else { resolve(false); return }
            MacMicrophonePermission.request(
                site,
                stillCurrent: {
                    guard let bridge, stillCurrent() else { return false }
                    return MacMicrophonePermission.origin(for: URL(string: bridge.currentURL())) == site
                },
                completion: resolve
            )
        }
        bridge.onJavaScriptDialog = { [weak self] type, message, defaultText, resolve in
            Task { @MainActor in
                self?.enqueueJavaScriptDialog(
                    type: type,
                    message: message,
                    defaultText: defaultText,
                    resolve: resolve
                )
            }
        }

        bridge.onOpenTab = { [weak self] url in
            MainActor.assumeIsolated { self?.onOpenTab?(url) }
        }
        bridge.onAppLinkRequest = { [weak self] url, requester in
            MainActor.assumeIsolated {
                guard let self else { return }
                ExternalAppPrompt.present(ExternalAppRequest(url: url, requester: requester), from: self.containerView)
            }
        }
        bridge.onJavaScriptDialogReset = { [weak self] in
            Task { @MainActor in
                self?.dialogState.cancelCurrent()
            }
        }
        bridge.onCertificateError = { [weak self] info in
            MainActor.assumeIsolated {
                self?.handleCertificateError(info) ?? false
            }
        }
    }

    private func handleCertificateError(_ info: [AnyHashable: Any]) -> Bool {
        let urlString = info["url"] as? String ?? ""
        guard let url = URL(string: urlString), let host = url.host?.lowercased(), !host.isEmpty else {
            return false
        }
        let port = url.port ?? 443
        let fingerprint = (info["fingerprint"] as? String ?? "").uppercased()
        if !fingerprint.isEmpty,
           CertificateTrustStore.shared.isAllowed(partition: partition, host: host, port: port, fingerprint: fingerprint) {
            return true
        }
        let status = (info["certStatus"] as? NSNumber)?.intValue ?? 0
        let certError = (info["certError"] as? NSNumber)?.intValue ?? 0
        let (primary, reasons, message) = Self.classifyCEFStatus(status, certError: certError, host: host)
        let warning = CertificateWarning(
            url: urlString,
            host: host,
            port: port,
            reason: primary,
            reasons: reasons,
            message: message,
            subject: info["subject"] as? String ?? "",
            issuer: info["issuer"] as? String ?? "",
            fingerprint: fingerprint
        )
        if warning.matchesNavigation(pendingURL: lastRequestedURL ?? pendingURL, currentURL: currentURL) {
            certificateWarning = warning
            pendingURL = nil
            documentLoading = false
            onStateChange?()
        }
        return false
    }

    private static func classifyCEFStatus(
        _ status: Int,
        certError: Int,
        host: String
    ) -> (String, [String], String) {
        var reasons: [String] = []
        var phrases: [String] = []
        func appendReason(_ code: String, _ phrase: String) {
            if !reasons.contains(code) {
                reasons.append(code)
                phrases.append(phrase)
            }
        }
        if (status & (1 << 2)) != 0 || certError == -202 {
            appendReason("untrusted_root", "certificate authority is not trusted (self-signed or unknown CA)")
        }
        if (status & (1 << 0)) != 0 || certError == -200 {
            appendReason("hostname_mismatch", "certificate name does not match \(host)")
        }
        if (status & (1 << 1)) != 0 || certError == -201 {
            appendReason("date_invalid", "certificate is expired or not yet valid")
        }
        if (status & (1 << 6)) != 0 || certError == -206 {
            appendReason("revoked", "certificate has been revoked")
        }
        if reasons.isEmpty {
            appendReason("invalid", "certificate failed TLS verification")
        }
        return (reasons[0], reasons, "The server presented an untrusted certificate: \(phrases.joined(separator: "; ")).")
    }

    private func enqueueJavaScriptDialog(
        type: String,
        message: String,
        defaultText: String?,
        resolve: @escaping (Bool, String?) -> Void
    ) {
        let dialogType = DialogState.DialogType(rawValue: type) ?? .alert
        let dialog = DialogState.PendingDialog(type: dialogType, message: message, defaultText: defaultText) { result in
            resolve(result != nil, result)
        }
        dialogState.enqueue(dialog)
    }

    private func syncState() {
        let previousLoading = documentLoading
        guard let bridge else { return }
        currentURL = URL(string: bridge.currentURL())
        currentTitle = bridge.currentTitle()
        documentLoading = bridge.isLoading()
        estimatedProgress = bridge.loadingProgress()
        canGoBack = bridge.canGoBack()
        canGoForward = bridge.canGoForward()
        if documentLoading, !previousLoading {
            NotificationCenter.default.post(name: .kelpieBrowserDocumentChanged, object: connectionTabID)
            documentNavigationStart = Date()
            capturedDocumentResponseURL = nil
            BrowserDiagnostics.forTarget(self).documentResponse = nil
        } else if !documentLoading, previousLoading {
            recordCompletedDocumentNavigation()
            NotificationCenter.default.post(name: .kelpieChromiumDocumentLoaded, object: nil)
        }
        onStateChange?()
    }

    // MARK: - RendererEngine

    func makeView() -> NSView {
        containerView
    }

    func clearNavigationError() {
        bridge?.clearNavigationError()
    }

    func startDownload(url: URL, store: DownloadStore) async -> DownloadStore.Record {
        await store.awaitChromiumStart(url: url.absoluteString, tabId: connectionTabID) {
            bridge?.startDownload(url.absoluteString)
        }
    }

    func load(url: URL) {
        guard !isRetired else { return }
        bridge?.clearNavigationError()
        certificateWarning = nil
        lastRequestedURL = url
        pendingURL = url
        estimatedProgress = 0
        currentURL = url
        documentNavigationStart = Date()
        capturedDocumentResponseURL = nil
        BrowserDiagnostics.forTarget(self).documentResponse = nil
        onStateChange?()
        prepareAttachedSurface()
    }

    @discardableResult
    func proceedPastCertificateWarning() -> URL? {
        guard !isRetired, let warning = certificateWarning, let url = URL(string: warning.url) else { return nil }
        CertificateTrustStore.shared.allow(
            partition: partition,
            host: warning.host,
            port: warning.port,
            fingerprint: warning.fingerprint
        )
        certificateWarning = nil
        load(url: url)
        return url
    }

    func cancelCertificateWarning() {
        guard certificateWarning != nil else { return }
        certificateWarning = nil
        onStateChange?()
    }

    func willDeactivate() {
        isActive = false
        surfaceRefreshTask?.cancel()
        bridge?.setHidden(true)
    }

    func didActivate() {
        guard !isRetired, !isActive else { return }
        isActive = true
        bridge?.setHidden(false)
        scheduleSurfaceRefresh()
        Task { @MainActor [weak self] in self?.prepareAttachedSurface() }
    }

    func viewportDidChange() {
        scheduleSurfaceRefresh()
    }

    func goBack() { certificateWarning = nil; bridge?.goBack() }
    func goForward() { certificateWarning = nil; bridge?.goForward() }
    func reload() {
        if let urlString = certificateWarning?.url, let url = URL(string: urlString) {
            load(url: url)
            return
        }
        certificateWarning = nil
        bridge?.reload()
    }
    func hardReload() { certificateWarning = nil; bridge?.reloadIgnoringCache() }

    func evaluateJS(_ script: String) async throws -> Any? {
        guard let bridge else { throw HandlerError.noWebView }
        return try await withCheckedThrowingContinuation { continuation in
            bridge.evaluateJavaScript(script) { result, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let jsonString = result {
                    if let data = jsonString.data(using: .utf8),
                       let parsed = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
                        continuation.resume(returning: parsed)
                    } else {
                        continuation.resume(returning: jsonString)
                    }
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    func evaluateBrowserControlJS(_ script: String) async throws -> Any? {
        try await evaluateBrowserControlJS(script, whileAllowed: { true })
    }

    func evaluateBrowserControlJS(_ script: String, whileAllowed: @escaping () -> Bool) async throws -> Any? {
        guard let bridge else { throw HandlerError.noWebView }
        return try await withCheckedThrowingContinuation { continuation in
            bridge.evaluateBrowserControl(
                script,
                stillAvailable: { [weak self, weak bridge] in bridge != nil && self?.bridge === bridge && whileAllowed() },
                completion: { result, error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: result) }
                }
            )
        }
    }

    func takeSnapshot() async throws -> NSImage {
        guard let bridge else { throw HandlerError.noWebView }
        guard let data = await withCheckedContinuation({ (cont: CheckedContinuation<Data?, Never>) in
            bridge.takeScreenshot { pngData in
                cont.resume(returning: pngData as Data?)
            }
        }) else {
            throw HandlerError.noWebView
        }
        guard let image = NSImage(data: data) else {
            throw HandlerError.noWebView
        }
        return image
    }

    private func scheduleSurfaceRefresh() {
        surfaceRefreshTask?.cancel()
        surfaceRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for _ in 0..<3 {
                try? await Task.sleep(nanoseconds: 120_000_000)
                guard !Task.isCancelled else { return }
                guard let bridge else { return }
                guard surfaceReady else { continue }
                containerView.layoutSubtreeIfNeeded()
                bridge.setHidden(false)
                bridge.resize(to: containerView.bounds.size)
            }
        }
    }

    private func recordCompletedDocumentNavigation() {
        guard let url = currentURL?.absoluteString,
              !url.isEmpty,
              capturedDocumentResponseURL != url else {
            return
        }

        NetworkTrafficStore.shared.appendDocumentNavigation(
            url: url,
            statusCode: bridge?.mainFrameHTTPStatusCode() ?? 0,
            contentType: "",
            startedAt: documentNavigationStart
        )
        BrowserDiagnostics.forTarget(self).documentResponse = (url, bridge?.mainFrameHTTPStatusCode() ?? 0, "")
        capturedDocumentResponseURL = url
    }
}
#endif
