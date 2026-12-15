#if !KELPIE_WEBKIT_ONLY
@_implementationOnly import KelpieChromium
#endif
import Foundation
import AppKit
import Network
import Darwin

/// Observable state for the HTTP server, mDNS, and renderer management.
@MainActor
final class ServerState: ObservableObject {
    @Published var isServerRunning = false
    @Published var isMDNSAdvertising = false
    @Published var ipAddress: String = "0.0.0.0"
    @Published var isScriptRecording = false
    @Published var shellToastMessage: String?
    @Published private(set) var deviceInfo: DeviceInfo
    let viewportState = ViewportState()

    let router = Router()
    let handlerContext = HandlerContext()
    let scriptPlaybackState = ScriptPlaybackState()
    let pairingStore = PairingStore()
    lazy var pairingCoordinator = PairApprovalCoordinator(store: pairingStore)

    /// The renderer state is supplied to `startHTTPServer(rendererState:)`.
    /// Optional only because the view-model is created before the view layer
    /// constructs `RendererState`. Once HTTP serving begins, it is guaranteed
    /// non-nil because `startHTTPServer` stores it before `registerHandlers()`.
    private(set) var rendererState: RendererState?

    // Renderers are created on first use and cached for instant switching
    var wkRenderer: WKWebViewRenderer?

    /// Called by BrowserView when the active tab changes so the tab's renderer
    /// becomes the target for all handlers.
    func setActiveWebKitRenderer(_ renderer: WKWebViewRenderer) {
        if !handlerContext.targetsRegisteredTabs { router.invalidateAllBrowserReferences() }
        renderer.onScriptMessage = { [weak self] name, body in
            self?.handlerContext.handleScriptMessage(name: name, body: body)
        }
        if !handlerContext.targetsRegisteredTabs {
            wkRenderer = renderer
            handlerContext.renderer = renderer
            handlerContext.activeEngineIsChromium = false
        }
    }
    private var httpServer: HTTPServer?
    private var toastDismissTask: Task<Void, Never>?
    private weak var scriptRecordingWindow: NSWindow?
    private var scriptRecordingWasFullscreen = false

    init(port: UInt16 = 8420) {
        self.deviceInfo = DeviceInfo.current(port: Int(port))
        self.ipAddress = Self.getLocalIPAddress()
    }

    /// Starts the HTTP server and binds the supplied renderer state into
    /// every handler that needs it. The renderer state must be supplied
    /// here (not as a separate property assignment) so handler registration
    /// can read it without force-unwrapping.
    func startHTTPServer(rendererState: RendererState, listen: Bool = true) {
        // Idempotent: the server is started eagerly at app launch and again from
        // the window's onAppear safety net — only the first call binds the socket.
        guard httpServer == nil else { return }
        self.rendererState = rendererState
        let preferredPort = UInt16(deviceInfo.port)
        let resolvedPort = listen ? Self.firstAvailablePort(startingAt: preferredPort) : preferredPort
        if Int(resolvedPort) != deviceInfo.port {
            print("[ServerState] Port \(preferredPort) in use, falling back to \(resolvedPort)")
            deviceInfo = DeviceInfo.current(port: Int(resolvedPort))
        }

        // Start only the selected renderer. Chromium/CEF stays fully lazy so a
        // WebKit launch does not run CEF startup observers before they are
        // needed; CEFRenderer initializes CEF when Chromium is selected.
        let startEngine = rendererState.activeEngine
        let activeRenderer = renderer(for: startEngine)
        handlerContext.renderer = activeRenderer
        handlerContext.targetsRegisteredTabs = true
        handlerContext.rendererSwitchInProgress = { [weak rendererState] in rendererState?.isSwitching == true }
        handlerContext.activeEngineIsChromium = (startEngine == .chromium)
        handlerContext.defaultCookies.adoptInitialEngine(startEngine == .chromium ? .chromium : .webkit)
        DefaultCookieStore.removeRetiredJar()

        registerHandlers(rendererState: rendererState)
        guard listen else { return }
        let server: HTTPServer
        do {
            server = try HTTPServer(
                port: resolvedPort,
                router: router,
                pairingStore: pairingStore,
                deviceInfo: deviceInfo
            )
        } catch {
            print("[ServerState] Failed to construct HTTPServer for port \(resolvedPort): \(error)")
            isServerRunning = false
            isMDNSAdvertising = false
            return
        }
        server.onPendingPairChanged = { [weak self] in
            self?.pairingCoordinator.refresh()
        }
        server.onBonjourStateChange = { [weak self] isAdvertising in
            Task { @MainActor in
                self?.isMDNSAdvertising = isAdvertising
            }
        }
        server.onStateChange = { [weak self] isRunning in
            Task { @MainActor in
                self?.isServerRunning = isRunning
            }
        }
        // Publish the Bonjour TXT only after the underlying NWListener has
        // transitioned to `.ready`. Advertising earlier races the socket and
        // causes ECONNREFUSED for fast clients (the CLI's mDNS-resolve loop).
        server.onReady = { [weak self] in
            Task { @MainActor in
                self?.startMDNS()
            }
        }
        // Prune partition map entries whose engine store has vanished and record
        // any orphaned store. Corrective only: `PartitionRegistry` loads its map
        // synchronously at init, so resolution is already correct and a request
        // landing mid-pass sees at worst an entry this pass was about to drop.
        Task { @MainActor in
            await PartitionRegistry.shared.reconcile()
        }

        httpServer = server
        httpServer?.start()
    }

    private func registerHandlers(rendererState: RendererState) {
        let ctx = handlerContext
        ctx.browserRouter = router
        ctx.scriptPlaybackState = scriptPlaybackState
        router.handlerContext = ctx
        router.scriptPlaybackState = scriptPlaybackState

        registerToastHandler()
        registerReportIssueHandler()

        NavigationHandler(context: ctx).register(on: router)
        ScreenshotHandler(context: ctx).register(on: router)
        DOMHandler(context: ctx).register(on: router)
        DownloadHandler(context: ctx).register(on: router)
        InteractionHandler(context: ctx).register(on: router)
        TapCalibrationHandler().register(on: router)
        ScrollHandler(context: ctx).register(on: router)
        CoordinateDiagnosticsHandler(context: ctx).register(on: router)
        DeviceHandler(
            context: ctx,
            deviceInfo: deviceInfo,
            viewportState: viewportState
        ).register(on: router)
        EvaluateHandler(context: ctx).register(on: router)
        ConsoleHandler(context: ctx).register(on: router)
        NetworkHandler(context: ctx).register(on: router)
        WebSocketHandler(context: ctx).register(on: router)
        MutationHandler(context: ctx).register(on: router)
        ShadowDOMHandler(context: ctx).register(on: router)
        BrowserManagementHandler(context: ctx, viewportState: viewportState).register(on: router)
        LLMHandler(context: ctx).register(on: router)
        BookmarkHandler(context: ctx).register(on: router)
        HistoryHandler(context: ctx).register(on: router)
        NetworkInspectorHandler(context: ctx).register(on: router)
        AIHandler(context: ctx, router: router).register(on: router)
        Snapshot3DHandler(context: ctx).register(on: router)
        CommentaryHandler(context: ctx).register(on: router)
        HighlightHandler(context: ctx).register(on: router)
        SwipeHandler(context: ctx).register(on: router)
        ScriptHandler(
            context: ctx,
            router: router,
            playbackState: scriptPlaybackState,
            setRecordingMode: { [weak self] isRecording in
                await self?.setScriptRecording(isRecording)
            }
        ).register(on: router)

        // Renderer switching handler
        RendererHandler(
            context: ctx,
            rendererState: rendererState,
            onSwitch: { [weak self] engine in
                await self?.switchRenderer(to: engine)
            }
        ).register(on: router)
    }

    @MainActor
    private func registerToastHandler() {
        router.register("toast") { body in
            guard let message = body["message"] as? String else {
                return errorResponse(code: "MISSING_PARAM", message: "message is required")
            }
            await self.showShellToast(message)
            return successResponse(["message": message])
        }
    }

    @MainActor
    private func registerReportIssueHandler() {
        router.register("report-issue") { [deviceInfo] body in
            guard body["category"] is String else {
                return errorResponse(code: "MISSING_PARAM", message: "category is required")
            }
            guard body["command"] is String else {
                return errorResponse(code: "MISSING_PARAM", message: "command is required")
            }
            do {
                let record = try FeedbackStore.save(
                    payload: body,
                    platform: "macos",
                    deviceID: deviceInfo.id,
                    deviceName: deviceInfo.name
                )
                return successResponse([
                    "reportId": record.reportID,
                    "storedAt": record.storedAt,
                    "platform": "macos",
                    "deviceId": deviceInfo.id
                ])
            } catch {
                return errorResponse(code: "WEBVIEW_ERROR", message: error.localizedDescription)
            }
        }
    }

    /// Switches the active renderer, carrying the default cookie store across.
    func switchRenderer(to engine: RendererState.Engine) async {
        guard RendererState.Engine.allCases.contains(engine) else { return }
        guard let rendererState else { return }
        guard engine != rendererState.activeEngine, !rendererState.isSwitching else { return }
        if engine == .chromium, !WindowRegistry.shared.openPartitionNames().isEmpty { return }

        rendererState.isSwitching = true
        defer { rendererState.isSwitching = false }

        // Creating the first Chromium renderer opens its global cookie manager.
        // Copying before that point would silently miss every WebKit cookie.
        let incoming = renderer(for: engine)
        #if !KELPIE_WEBKIT_ONLY
        guard engine != .chromium || CEFGlobalCookies.isAvailable else {
            showShellToast("Chromium could not start. Your tabs are still in WebKit.")
            return
        }
        #endif

        // Stop any background activity on the outgoing renderer before async work
        // so its tasks don't interleave with CEF's main-thread RunLoop source.
        handlerContext.renderer?.willDeactivate()

        // The incoming engine's store takes over the outgoing one's cookies, then
        // becomes the live default store; sync rebases onto it without stamping.
        await handlerContext.cookieSync?.rendererWillSwitch()
        await handlerContext.defaultCookies.switchEngine(to: engine == .chromium ? .chromium : .webkit)
        let entries = WindowRegistry.shared.allEntriesIncludingDetached()
        for entry in entries { entry.tabStore.selectEngine(engine) }
        handlerContext.renderer = incoming
        handlerContext.activeEngineIsChromium = (engine == .chromium)
        await handlerContext.cookieSync?.rendererDidSwitch()

        rendererState.activeEngine = engine
        if let tab = WindowRegistry.shared.defaultEntry()?.tabStore.activeTab, !tab.isStartPage,
           let target = handlerContext.renderer {
            await waitForRendererAttachment(target)
        }

        if engine == .chromium {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 120_000_000)
                _ = self?.viewportState.reapplyCurrentConfiguration()
            }
        }

        // Update the advertised TXT record with the active engine.
        startMDNS()
    }

    func setScriptRecording(_ isRecording: Bool) {
        guard self.isScriptRecording != isRecording else { return }
        self.isScriptRecording = isRecording

        if isRecording {
            let window = WindowRegistry.shared.defaultEntry()?.ownedWindow
            scriptRecordingWindow = window
            scriptRecordingWasFullscreen = window?.styleMask.contains(.fullScreen) ?? false
            if let window, !scriptRecordingWasFullscreen {
                window.toggleFullScreen(nil)
            }
            return
        }

        let window = scriptRecordingWindow
        if let window, !scriptRecordingWasFullscreen, window.styleMask.contains(.fullScreen) {
            window.toggleFullScreen(nil)
        }
        scriptRecordingWindow = nil
        scriptRecordingWasFullscreen = false
    }

    func requestScriptAbort() {
        _ = scriptPlaybackState.requestAbort()
    }

    private func renderer(for engine: RendererState.Engine) -> any RendererEngine {
        switch engine {
        case .webkit:
            if let wkRenderer {
                return wkRenderer
            }
            let renderer = WKWebViewRenderer()
            renderer.onScriptMessage = { [weak self] name, body in
                self?.handlerContext.handleScriptMessage(name: name, body: body)
            }
            wkRenderer = renderer
            return renderer
        case .chromium:
            #if KELPIE_WEBKIT_ONLY
            preconditionFailure("Chromium is unavailable in this build")
            #else
            let renderer = CEFRenderer()
            renderer.onScriptMessage = { [weak self] name, body in
                self?.handlerContext.handleScriptMessage(name: name, body: body)
            }
            return renderer
            #endif
        }
    }

    private func waitForRendererAttachment(_ renderer: any RendererEngine) async {
        let view = renderer.makeView()
        for _ in 0..<20 {
            if view.window != nil {
                return
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    func startMDNS() {
        let engine = rendererState?.activeEngine.rawValue ?? "webkit"
        httpServer?.configureBonjourService(
            name: deviceInfo.name,
            type: "_kelpie._tcp",
            txtRecord: NWTXTRecord(deviceInfo.txtRecord(engine: engine))
        )
    }

    func stop() {
        httpServer?.stop()
        isServerRunning = false
        isMDNSAdvertising = false
    }

    func showShellToast(_ message: String) {
        toastDismissTask?.cancel()
        shellToastMessage = message

        toastDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            self?.shellToastMessage = nil
        }
    }

    private static func getLocalIPAddress() -> String {
        var address = "0.0.0.0"
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return address }
        defer { freeifaddrs(ifaddr) }

        for ptr in sequence(first: firstAddr, next: { $0.pointee.ifa_next }) {
            let interface = ptr.pointee
            let addrFamily = interface.ifa_addr.pointee.sa_family
            if addrFamily == UInt8(AF_INET) {
                let name = String(cString: interface.ifa_name)
                if name == "en0" || name == "en1" {
                    var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    getnameinfo(
                        interface.ifa_addr,
                        socklen_t(interface.ifa_addr.pointee.sa_len),
                        &hostname,
                        socklen_t(hostname.count),
                        nil,
                        0,
                        NI_NUMERICHOST
                    )
                    address = String(cString: hostname)
                    break
                }
            }
        }
        return address
    }

    private static func firstAvailablePort(startingAt preferredPort: UInt16, attempts: UInt16 = 32) -> UInt16 {
        for offset in UInt16(0)..<attempts {
            let candidate = preferredPort &+ offset
            if reservedPorts.contains(candidate) {
                continue
            }
            if canBind(port: candidate) {
                return candidate
            }
        }
        return preferredPort
    }

    private static func canBind(port: UInt16) -> Bool {
        let fd = socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        var reuseAddress: Int32 = 1
        let optionLength = socklen_t(MemoryLayout<Int32>.size)
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuseAddress, optionLength)

        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_port = port.bigEndian
        address.sin6_addr = in6addr_any

        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                bind(fd, socketAddress, socklen_t(MemoryLayout<sockaddr_in6>.size)) == 0
            }
        }
    }

    private static var reservedPorts: Set<UInt16> {
        var ports: Set<UInt16> = []
        #if DEBUG
        ports.insert(8421) // Reserved for AppReveal on debug builds.
        #endif
        return ports
    }
}
