import WebKit

struct CompatibilityHandler {
    let context: HandlerContext
    var capture: @MainActor @Sendable (Bool) async -> [String: Any] = { refresh in
        await BrowserIdentityCapture.capture(refresh: refresh)
    }

    func register(on router: Router) {
        router.register("get-compatibility-mode") { body in await request(body, operation: .status) }
        router.register("set-compatibility-mode") { body in await request(body, operation: .set) }
        router.register("refresh-compatibility-mode") { body in await request(body, operation: .refresh) }
    }

    private enum Operation { case status, set, refresh }

    @MainActor
    private func request(_ body: [String: Any], operation: Operation) async -> [String: Any] {
        if operation == .refresh && body["tabId"] == nil {
            var result = await capture(true)
            result.removeValue(forKey: "overrides")
            return result
        }
        guard let id = body["tabId"] as? String, !id.isEmpty else {
            return errorResponse(code: "INVALID_PARAMS", message: "tabId is required")
        }
        if operation == .set {
            guard let flag = body["enabled"], CFGetTypeID(flag as CFTypeRef) == CFBooleanGetTypeID() else {
                return errorResponse(code: "INVALID_PARAMS", message: "enabled must be a boolean")
            }
        }
        guard let target = resolve(id, body: body) else {
            return errorResponse(code: "TAB_NOT_FOUND", message: "Unknown compatibility tab")
        }
        if operation == .status { return successResponse(target.status(id)) }

        let profile = KelpieStorage.profileID
        var identity: BrowserIdentity?
        var cached: Bool?
        if operation == .refresh || body["enabled"] as? Bool == true {
            let result = await capture(operation == .refresh)
            guard result["success"] as? Bool == true else { return result }
            guard let decoded = BrowserIdentity(result) else {
                return errorResponse(code: "WEBVIEW_ERROR", message: "Invalid browser identity")
            }
            identity = decoded
            cached = result["cached"] as? Bool
        }
        guard !Task.isCancelled, profile == KelpieStorage.profileID,
              resolve(id, body: body)?.renderer === target.renderer else {
            return errorResponse(code: "TAB_CHANGED", message: "The compatibility tab closed or changed")
        }
        guard await target.apply(identity) else {
            return errorResponse(code: "WEBVIEW_ERROR", message: "The renderer could not apply the browser identity")
        }
        var fields = target.status(id)
        if let cached { fields["cached"] = cached }
        return successResponse(fields)
    }

    // The separate single-view server has no tab store. Keep its state only
    // while that exact renderer exists.
    @MainActor private static let singleViews = NSMapTable<AnyObject, TabCompatibility>.weakToStrongObjects()

    @MainActor
    private static func singleView(_ renderer: AnyObject) -> TabCompatibility {
        if let existing = singleViews.object(forKey: renderer) { return existing }
        let state = TabCompatibility()
        singleViews.setObject(state, forKey: renderer)
        return state
    }

    @MainActor
    private func resolve(_ id: String, body: [String: Any]) -> Target? {
        #if os(iOS)
        guard let view = context.targetView(tabId: id) else { return nil }
        let state = context.tabStore?.controllableTab(hosting: view)?.compatibility ?? Self.singleView(view)
        return Target(renderer: view, state: state)
        #else
        let window = HandlerContext.windowId(from: body)
        if context.activeEngineIsChromium && !context.targetsRegisteredTabs {
            guard id == "chromium", let renderer = context.renderer else { return nil }
            return Target(renderer: renderer, state: Self.singleView(renderer))
        }
        guard let uuid = UUID(uuidString: id),
              let store = context.tabStore(windowId: window, tabId: id),
              let tab = store.tabs.first(where: { $0.id == uuid }),
              let renderer = try? context.resolveRenderer(windowId: window, tabId: id) else { return nil }
        if let webKit = renderer as? WKWebViewRenderer {
            return Target(renderer: webKit.webView, state: tab.compatibility)
        }
        return Target(renderer: renderer, state: tab.compatibility)
        #endif
    }

    @MainActor
    private struct Target {
        let renderer: AnyObject
        let state: TabCompatibility

        func status(_ id: String) -> [String: Any] {
            state.status(tabId: id, chromium: !(renderer is WKWebView))
        }

        func apply(_ identity: BrowserIdentity?) async -> Bool {
            if identity == nil && !state.enabled { return true }
            if let view = renderer as? WKWebView {
                state.apply(identity, to: view)
                return true
            }
            #if os(macOS) && !KELPIE_WEBKIT_ONLY
            if let chromium = renderer as? CEFRenderer, await chromium.applyCompatibility(identity) {
                state.recordChromium(identity)
                return true
            }
            #endif
            return false
        }
    }
}
