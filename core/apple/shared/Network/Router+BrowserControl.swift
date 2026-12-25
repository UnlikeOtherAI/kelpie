import Foundation
import WebKit

/// Keep the named world alive: WebKit releases its globals with its last world owner.
@MainActor
enum BrowserControlWebKit {
    static let world = WKContentWorld.world(name: "KelpieBrowserControl")

    static func evaluate(_ expression: String, in webView: WKWebView) async throws -> Any? {
        try await withCheckedThrowingContinuation { continuation in
            webView.evaluateJavaScript(expression, in: nil, in: world) { result in
                continuation.resume(with: result.map { Optional($0) })
            }
        }
    }
}

/// Remote inference and local models retain their distinct existing admission policies.
enum BrowserAgentAdmission {
    case remote
    case localReadOnly(vision: Bool)

    func methods(allowActions: Bool) -> Set<String> {
        switch self {
        case .remote:
            return Set(OpenAIBrowserToolCatalog.tools(allowActions: allowActions).map(\.routerMethod) + ["get-tabs", "get-current-url", "type"])
        case .localReadOnly(let vision):
            var methods: Set<String> = [
                "get-tabs", "get-current-url", "get-page-text", "get-dom", "query-selector", "query-selector-all",
                "get-element-text", "get-attributes", "find-element", "get-form-state", "get-js-errors",
                "get-console-messages", "get-network-log", "get-resource-timeline", "get-cookies", "get-storage",
                "get-links", "get-visible-elements", "get-accessibility-tree"
            ]
            if vision { methods.insert("screenshot") }
            return methods
        }
    }
}

/// HTTP transport admission runs after the existing bearer/pairing middleware.
enum BrowserMCPTransport {
    static func refusal(_ request: ParsedHTTPRequest) -> PairingHTTPResponse? {
        if request.headers["origin"] != nil {
            return .error(status: 403, code: "FORBIDDEN", message: "Browser Origin is not permitted on this native endpoint")
        }
        if let versions = request.headers["mcp-protocol-version"], versions != ["2025-06-18"] {
            return .error(status: 400, code: "UNSUPPORTED_PROTOCOL", message: "Unsupported MCP protocol version")
        }
        guard request.method == "POST" else {
            return .error(status: 405, code: "METHOD_NOT_ALLOWED", message: "This MCP transport accepts POST only")
        }
        return nil
    }
}

extension Router {
    @MainActor
    private var browserProfile: String {
        #if os(iOS)
        return "ios"
        #else
        if handlerContext?.targetsRegisteredTabs == true { return "macos" }
        return handlerContext?.activeEngineIsChromium == true ? "chromium" : "webkit"
        #endif
    }

    /// One captured, owned renderer supplies model grounding without changing the visible tab.
    @MainActor
    func pageObservation(tabId: String?) async -> [String: Any] {
        guard let context = handlerContext else { return errorResponse(code: "NO_WEBVIEW", message: "No browser renderer") }
        let target: String
        #if os(iOS)
        target = tabId ?? selectedBrowserTabId ?? "external"
        let view: WKWebView?
        if let store = context.tabStore {
            view = UUID(uuidString: target).flatMap { store.controllableTab(id: $0)?.webView }
        } else { view = target == "external" ? context.webView : nil }
        guard let view else { return errorResponse(code: "TAB_NOT_FOUND", message: "The context tab is unavailable") }
        let owned: @MainActor () -> Bool = {
            if let store = context.tabStore {
                guard let uuid = UUID(uuidString: target) else { return false }
                return store.controllableTab(id: uuid)?.liveWebView === view
            }
            return context.webView === view
        }
        #else
        let external = tabId == nil && !context.activeEngineIsChromium && selectedBrowserTabId == nil
        target = tabId ?? selectedBrowserTabId ?? (context.activeEngineIsChromium ? "chromium" : "external")
        guard let renderer = try? context.resolveRenderer(tabId: external ? nil : target) else {
            return errorResponse(code: "TAB_NOT_FOUND", message: "The context tab is unavailable")
        }
        let profile = browserProfile
        let owned: @MainActor () -> Bool = { [weak self] in
            guard let self, self.browserProfile == profile else { return false }
            if external && (self.selectedBrowserTabId != nil || context.tabStore(windowId: nil, tabId: nil) != nil) { return false }
            guard let current = try? context.resolveRenderer(
                tabId: external ? nil : target,
                restoreIfDormant: false,
                markAgentActivity: false
            ) else { return false }
            return current === renderer
        }
        #endif
        let gateway = BrowserControlGateway(
            methods: ["get-current-url"],
            extensions: [],
            targeting: "direct",
            allowActions: false,
            lease: browserLease,
            dispatch: { method, params, mutates in
                guard method == "browser-control-evaluate", !mutates, owned(), let expression = params["expression"] as? String else {
                    return errorResponse(code: "TAB_CHANGED", message: "The context renderer changed")
                }
                do {
                    #if os(iOS)
                    let result = try await BrowserControlWebKit.evaluate(expression, in: view)
                    #else
                    let result = try await renderer.evaluateBrowserControlJS(expression)
                    #endif
                    guard owned() else { return errorResponse(code: "TAB_CHANGED", message: "The context renderer changed") }
                    return successResponse(["result": result ?? NSNull()])
                } catch { return errorResponse(code: "WEBVIEW_ERROR", message: "Fixed page observation failed") }
            },
            authorize: { request, mutates in
                !mutates && request["method"] as? String == "tab.snapshot" && request["tabId"] as? String == target && owned()
            }
        )
        return await gateway.request(["version": 1, "method": "tab.snapshot", "tabId": target,
                                      "params": ["maxChars": 12000, "maxElements": 200]])
    }

    @MainActor
    func browserControl(
        _ body: [String: Any],
        authorizeAccountStep: BrowserControlGateway.Authorize? = nil,
        dispatchAccountStep: BrowserControlGateway.Dispatch? = nil
    ) async -> [String: Any] {
        await directGateway().request(body, authorizeAccountStep: authorizeAccountStep, dispatchAccountStep: dispatchAccountStep)
    }

    @MainActor
    func browserMCP(_ body: [String: Any]) async -> [String: Any] {
        let persistent = directGateway()
        if let method = persistent.extensionMethod(body), ["ai-infer", "ai-record"].contains(method) {
            // Long-running product inference/recording gets its own coordinator;
            // the persistent browser handle remains available for explicit calls.
            let gateway = makeBrowserGateway(allowActions: true, pinnedTabId: nil, agent: false)
            return await gateway.request(body, mcp: true)
        }
        return await persistent.request(body, mcp: true)
    }

    @MainActor
    private func directGateway() -> BrowserControlGateway {
        if let browserGateway, browserGatewayProfile == browserProfile { return browserGateway }
        let gateway = makeBrowserGateway(allowActions: true, pinnedTabId: nil, agent: false)
        browserGateway = gateway
        browserGatewayProfile = browserProfile
        return gateway
    }

    @MainActor
    func makeBrowserGateway(allowActions: Bool, pinnedTabId: String?, agent: Bool, admission: BrowserAgentAdmission = .remote) -> BrowserControlGateway {
        #if os(iOS)
        let platform: Int32 = 0
        #else
        let platform: Int32 = 2
        #endif
        var methods = registeredMethods
        #if os(macOS)
        if browserProfile == "chromium", handlerContext?.targetsRegisteredTabs != true { methods.removeAll { ["new-tab", "switch-tab", "close-tab"].contains($0) } }
        #endif
        if agent {
            let allowed = admission.methods(allowActions: allowActions)
            methods = methods.filter { allowed.contains($0) }
        }
        let extensions = BrowserControlGateway.extensions(platform: platform, methods: methods)
        let profile = browserProfile
        let gateway = BrowserControlGateway(
            methods: methods,
            extensions: extensions,
            targeting: "direct",
            allowActions: allowActions,
            lease: browserLease,
            dispatch: { [weak self] method, params, mutates in
                guard let self, self.browserProfile == profile else { return errorResponse(code: "RENDERER_CHANGED", message: "Renderer changed") }
                if agent && !self.agentTargetAllowed(tabId: pinnedTabId) {
                    return errorResponse(code: "TAB_CHANGED", message: "The pinned tab is no longer visible")
                }
                if mutates, method != "new-tab" { self.invalidateAllBrowserReferences(tabId: params["tabId"] as? String) }
                let result = await self.browserDispatch(method: method, params: params, pinnedTabId: agent ? pinnedTabId : nil)
                // A successful set-renderer deliberately changes the profile.
                // Every other request must still finish in its original engine.
                let switched = !agent && method == "set-renderer" && result["success"] as? Bool == true
                    && params["engine"] as? String == self.browserProfile && result["engine"] as? String == self.browserProfile
                guard self.browserProfile == profile || switched else {
                    return errorResponse(code: "RENDERER_CHANGED", message: "Renderer changed")
                }
                guard !agent || self.agentTargetAllowed(tabId: pinnedTabId) else {
                    return errorResponse(code: "TAB_CHANGED", message: "The pinned tab is no longer visible")
                }
                return result
            },
            authorize: { [weak self] request, mutates in
                guard let self, self.browserProfile == profile else { return false }
                guard !agent || (self.agentTargetAllowed(tabId: pinnedTabId) && (allowActions || !mutates)) else { return false }
                if agent {
                    let target = request["tabId"] as? String ?? (request["params"] as? [String: Any])?["tabId"] as? String
                    if let target, target != pinnedTabId { return false }
                    let window = (request["params"] as? [String: Any])?["windowId"]
                    if window != nil { return false }
                }
                return true
            }
        )
        browserGateways.removeAll { $0.gateway == nil }
        browserGateways.append(WeakBrowserGateway(gateway))
        return gateway
    }

    @MainActor
    private var selectedBrowserTabId: String? {
        #if os(iOS)
        return handlerContext?.tabStore?.activeBrowserTabID?.uuidString ?? (handlerContext?.webView != nil ? "external" : nil)
        #else
        return handlerContext?.selectedBrowserTabID
        #endif
    }

    @MainActor
    private func agentTargetAllowed(tabId: String?) -> Bool {
        selectedBrowserTabId == tabId
    }

    @MainActor
    func browserDispatch(method: String, params: [String: Any], pinnedTabId: String?) async -> [String: Any] {
        var params = params
        if let pinnedTabId { params["tabId"] = pinnedTabId }
        #if os(macOS)
        let previousEngine = handlerContext?.browserControlEngineName
        if handlerContext?.targetsRegisteredTabs != true {
            handlerContext?.browserControlEngineName = handlerContext?.renderer?.engineName
        }
        defer { handlerContext?.browserControlEngineName = previousEngine }
        #endif
        if method == "browser-control-evaluate" {
            guard let expression = params["expression"] as? String, let context = handlerContext else {
                return errorResponse(code: "NO_WEBVIEW", message: "No renderer")
            }
            do {
                #if os(iOS)
                guard let webView = context.targetView(tabId: params["tabId"] as? String) else {
                    return errorResponse(code: "TAB_NOT_FOUND", message: "The target tab is unavailable")
                }
                try await context.waitForRestoredDocumentIfNeeded(webView)
                let result = try await BrowserControlWebKit.evaluate(expression, in: webView)
                guard context.targetView(tabId: params["tabId"] as? String) === webView else {
                    return errorResponse(code: "TAB_CHANGED", message: "The target renderer changed")
                }
                #else
                let targetTabId = params["tabId"] as? String
                let renderer = try await context.resolveReadyRenderer(tabId: targetTabId)
                let result = try await renderer.evaluateBrowserControlJS(expression)
                if context.targetsRegisteredTabs {
                    guard (try? context.resolveRenderer(
                        tabId: targetTabId,
                        restoreIfDormant: false,
                        markAgentActivity: false
                    )) === renderer else {
                        return errorResponse(code: "TAB_CHANGED", message: "The target renderer changed")
                    }
                }
                #endif
                return successResponse(["result": result ?? NSNull()])
            } catch { return errorResponse(code: "WEBVIEW_ERROR", message: "Fixed browser operation failed") }
        }
        if method == "get-tabs" {
            #if os(iOS)
            if let context = handlerContext, context.tabStore == nil, let webView = context.webView {
                return successResponse(["activeTab": "external", "tabs": [["id": "external", "active": true, "url": webView.url?.absoluteString ?? "", "title": webView.title ?? ""]]])
            }
            #endif
            #if os(macOS)
            if let context = handlerContext, context.activeEngineIsChromium, !context.targetsRegisteredTabs {
                return successResponse(["activeTab": "chromium", "tabs": [[
                    "id": "chromium", "active": true, "url": context.renderer?.currentURL?.absoluteString ?? "",
                    "title": context.renderer?.currentTitle ?? ""
                ]]])
            }
            #endif
            var result = await handle(method: method, body: params, browserGatewayDispatch: true).json
            if let windows = result["windows"] as? [[String: Any]] {
                result["tabs"] = windows.flatMap { $0["tabs"] as? [[String: Any]] ?? [] }
            }
            if let pinnedTabId, let tabs = result["tabs"] as? [[String: Any]] {
                result["tabs"] = tabs.filter { $0["id"] as? String == pinnedTabId }
                result["activeTab"] = pinnedTabId
            }
            return result
        }
        return await handle(method: method, body: params, browserGatewayDispatch: true).json
    }

    @MainActor
    func invalidateAllBrowserReferences(tabId: String? = nil) {
        for entry in browserGateways { entry.gateway?.invalidate(tabId: tabId) }
    }

    @MainActor
    func isBrowserMutation(method: String) -> Bool {
        // AI inference recursively uses the gateway; it is not itself a browser gesture.
        guard !method.hasPrefix("ai-"), method != "infer" else { return false }
        return directGateway().invalidates(method: method)
    }

    @MainActor
    func invalidateBrowserReferences(method: String, body: [String: Any]) {
        guard method != "new-tab" else { return }
        for entry in browserGateways where entry.gateway?.invalidates(method: method) == true {
            entry.gateway?.invalidate(tabId: body["tabId"] as? String)
        }
    }
}
