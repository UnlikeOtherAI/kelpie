#if !KELPIE_WEBKIT_ONLY
@_implementationOnly import KelpieChromium
#endif
#if !KELPIE_WEBKIT_ONLY
import AppKit

private struct PopupBridgeBox: @unchecked Sendable {
    let bridge: CEFBridge?
}

/// Chromium-based renderer conforming to RendererEngine.
/// Wraps CEFBridge (Obj-C++) and bridges callbacks to async/await.
@MainActor
final class CEFRenderer: RendererEngine {
    let engineName = "chromium"
    let connectionTabID: String

    static var cefInitialized = false
    static var messageLoopTimer: Timer?
    static var scheduledPumpDeadline: TimeInterval = .greatestFiniteMagnitude
    static var isPumpingWork = false
    static var pendingPumpDelayMs: Int64?
    static var liveRendererCount = 0

    var bridge: CEFBridge?
    weak var compatibility: TabCompatibility?
    var restoringCompatibility = false
    let containerView: CEFHostView
    var pendingURL: URL?
    var isActive = false
    var isRetired = false
    var isBackgroundAgentActive = false
    private var lastSyncedWindowRect: NSRect = .zero
    private var documentNavigationStart = Date()
    private var capturedDocumentResponseURL: String?
    private var surfaceRefreshTask: Task<Void, Never>?
    private var cookieWait: Task<Void, Never>?
    private(set) var currentURL: URL?
    private(set) var currentTitle: String = ""
    var isLoading: Bool { pendingURL != nil || documentLoading }
    var documentLoading = false
    private(set) var canGoBack: Bool = false
    private(set) var canGoForward: Bool = false
    private(set) var estimatedProgress: Double = 0.0
    var certificateWarning: CertificateWarning?
    var partition: String?
    var lastNavigationError: String? { bridge?.lastNavigationError() }
    var lastRequestedURL: URL?

    var onStateChange: (() -> Void)?
    var onScriptMessage: ((_ name: String, _ body: [String: Any]) -> Void)?
    /// The page opened a new-window link that belongs in a tab.
    var onOpenTab: ((URL) -> Void)?
    /// The page opened a pop-up window; return a popup `CEFBridge` to host it in Kelpie.
    var onCreatePopup: ((URL?, CGSize) -> CEFBridge?)?
    /// CEF closed the browser natively (for example via `window.close()`).
    var onClose: (() -> Void)?
    let dialogState = DialogState()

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
        configureHostView()
    }

    init(tabID: UUID, partition: String?, popupBridge: CEFBridge, containerView: CEFHostView) {
        connectionTabID = tabID.uuidString
        self.partition = partition
        Self.ensureCEFInitialized()

        self.containerView = containerView
        self.containerView.wantsLayer = true
        self.containerView.isHidden = false
        self.bridge = popupBridge
        self.isActive = true
        Self.liveRendererCount += 1
        Self.scheduleMessagePumpWork(delayMs: 0)
        let initialAddress = popupBridge.currentURL()
        self.currentURL = initialAddress.isEmpty ? nil : URL(string: initialAddress)
        configureHostView()
        configureBridge(popupBridge)
        popupBridge.onBrowserClose = { [weak self] in
            MainActor.assumeIsolated { self?.onClose?() }
        }
    }

    private func configureHostView() {
        containerView.onBoundsReady = { [weak self] in
            self?.prepareAttachedSurface()
        }
        containerView.onGeometryDidChange = { [weak self] _ in
            self?.syncSurfaceGeometry(force: false)
        }
        containerView.onBecomeVisible = { [weak self] in
            Task { @MainActor in
                guard let self, self.surfaceReady else { return }
                self.bridge?.setHidden(false)
                self.prepareAttachedSurface()
                self.scheduleSurfaceRefresh()
            }
        }
        containerView.onBecomeHidden = { [weak self] in
            guard let self, !self.isBackgroundAgentActive else { return }
            self.bridge?.setHidden(true)
        }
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

    func prepareAttachedSurface() {
        guard Self.cefInitialized, !isRetired, containerView.window != nil, !containerView.bounds.isEmpty else { return }
        var createdBridge = false
        if bridge == nil {
            let viewHidden = !surfaceReady
            guard let bridge = CEFBridge(
                parentView: containerView,
                url: "about:blank",
                identifier: connectionTabID,
                initiallyHidden: viewHidden,
                partition: partition
            ) else { return }
            configureBridge(bridge)
            self.bridge = bridge
            createdBridge = true
            Self.liveRendererCount += 1
            Self.scheduleMessagePumpWork(delayMs: 0)
            bridge.setHidden(viewHidden && !isBackgroundAgentActive)
            restoreCompatibility(on: bridge)
            if !viewHidden { scheduleSurfaceRefresh() }
        }
        syncSurfaceGeometry(force: createdBridge)
        guard !restoringCompatibility, pendingURL != nil, hasSharedCookies(), let url = pendingURL else { return }
        pendingURL = nil
        if let bridge {
            documentLoading = true
            bridge.loadURL(url.absoluteString)
        }
    }

    /// The first ordinary page after launch waits until WebKit's cookies are in Chromium's
    /// store. Tabs opened later are prepared before they exist.
    private func hasSharedCookies() -> Bool {
        guard partition == nil, CEFGlobalCookies.isAvailable,
              let cookies = DefaultCookieStore.current, !cookies.isReadyForChromium else { return true }
        guard cookieWait == nil else { return false }
        cookieWait = Task { [weak self] in
            await cookies.synchronize()
            self?.cookieWait = nil
            self?.prepareAttachedSurface()
        }
        return false
    }

    private func syncSurfaceGeometry(force: Bool) {
        guard let bridge, !isRetired, containerView.window != nil, !containerView.bounds.isEmpty else { return }
        let subviewsChanged = containerView.syncSubviewsToBounds()
        let windowRect = containerView.convert(containerView.bounds, to: nil)
        let rectChanged = abs(windowRect.origin.x - lastSyncedWindowRect.origin.x) >= 0.5 ||
            abs(windowRect.origin.y - lastSyncedWindowRect.origin.y) >= 0.5 ||
            abs(windowRect.size.width - lastSyncedWindowRect.size.width) >= 0.5 ||
            abs(windowRect.size.height - lastSyncedWindowRect.size.height) >= 0.5
        guard force || subviewsChanged || rectChanged else { return }
        lastSyncedWindowRect = windowRect
        bridge.resize(to: containerView.bounds.size)
    }

    func retire() {
        guard !isRetired else { return }
        isRetired = true
        cookieWait?.cancel()
        cookieWait = nil
        if partition == nil { DefaultCookieStore.current?.synchronizeSoon() }
        certificateWarning = nil
        willDeactivate()
        pendingURL = nil
        onStateChange = nil
        onScriptMessage = nil
        onOpenTab = nil
        onCreatePopup = nil
        onClose = nil
        let view = containerView
        view.isHidden = true
        guard let bridge else {
            view.removeFromSuperview()
            return
        }
        bridge.onBrowserClose = nil
        bridge.onCreatePopup = nil
        self.bridge = nil
        Self.scheduleMessagePumpWork(delayMs: 0)
        bridge.retireEmbeddedBrowser {
            Self.liveRendererCount = max(0, Self.liveRendererCount - 1)
            view.removeFromSuperview()
        }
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
        bridge.onCreatePopup = { [weak self] url, size in
            MainActor.assumeIsolated {
                PopupBridgeBox(bridge: self?.onCreatePopup?(url, size))
            }.bridge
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
            if partition == nil, let currentURL { KelpieWebsiteData.store.recordVisit(to: currentURL) }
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
        if !isBackgroundAgentActive { bridge?.setHidden(true) }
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
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard let self, !Task.isCancelled, let bridge = self.bridge, self.surfaceReady else { return }
            bridge.setHidden(false)
            self.syncSurfaceGeometry(force: true)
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
