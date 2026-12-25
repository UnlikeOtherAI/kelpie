import AppKit
import Network
import SwiftUI
import WebKit
import XCTest
@testable import KelpieBrowser

@MainActor
final class AgentBackgroundTabTests: XCTestCase {
    func testBackgroundAgentWebKitSPADOMUpdatesPromptlyWithoutStealingFocus() async throws {
        let server = try LoopbackSPAFixtureServer()
        let port = try await server.start()
        defer { server.stop() }

        let baseURL = "http://127.0.0.1:\(port)/spa"
        let engine = RendererState()
        engine.activeEngine = .webkit
        let foregroundTab = KelpieBrowser.Tab(spec: TabSpec(engine: .webkit, persistent: false, dataStore: .nonPersistent()))
        foregroundTab.isStartPage = false
        let store = TabStore(isolatedTab: foregroundTab)

        let windowId = UUID().uuidString
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        let hostRoot = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let focusProbe = FocusProbeView(frame: NSRect(x: 8, y: 564, width: 300, height: 28))
        let rendererHosting = NSHostingView(rootView: RendererContainerView(
            chromeAppearance: BrowserChromeAppearance(),
            rendererState: engine,
            tabStore: store
        ))
        rendererHosting.frame = NSRect(x: 0, y: 0, width: 800, height: 556)
        hostRoot.addSubview(rendererHosting)
        hostRoot.addSubview(focusProbe)
        window.contentView = hostRoot
        window.orderBack(nil)
        XCTAssertTrue(window.makeFirstResponder(focusProbe))
        hostRoot.layoutSubtreeIfNeeded()

        WindowRegistry.shared.register(id: windowId, window: window, tabStore: store, ownsWindowChrome: false)
        WindowRegistry.shared.installCallbacks(
            for: windowId,
            callbacks: WindowRegistry.Callbacks(
                onNewTab: { spec in store.addTab(spec: spec) },
                onSwitchTab: { id in store.selectTab(id: id) },
                onCloseTab: { id in store.closeTab(id: id) },
                onWillLoad: {}
            )
        )
        defer {
            WindowRegistry.shared.unregister(id: windowId)
            window.orderOut(nil)
            window.contentView = nil
            store.closeAll()
        }

        let context = HandlerContext()
        context.targetsRegisteredTabs = true
        let router = Router()
        router.handlerContext = context
        BrowserManagementHandler(context: context, viewportState: ViewportState()).register(on: router)
        NavigationHandler(context: context).register(on: router)
        EvaluateHandler(context: context).register(on: router)
        InteractionHandler(context: context).register(on: router)
        ScreenshotHandler(context: context).register(on: router)

        let originalFirstResponder = window.firstResponder
        let opened = await router.handle(method: "new-tab", body: [
            "windowId": windowId,
            "engine": "webkit",
            "url": baseURL
        ]).json
        XCTAssertEqual(opened["success"] as? Bool, true)
        let bgTabID = try XCTUnwrap(opened["tabId"] as? String)
        let bgTab = try XCTUnwrap(store.tabs.first { $0.id.uuidString == bgTabID })

        XCTAssertEqual(store.activeTabID, foregroundTab.id, "Background new-tab must not switch foreground tab")
        XCTAssertTrue(window.firstResponder === originalFirstResponder, "Background tab must not steal keyboard focus")

        // Wait for initial SPA load in the background WebKit tab.
        try await waitUntil(timeout: 5.0) {
            let res = await router.handle(method: "evaluate", body: [
                "tabId": bgTabID,
                "expression": "document.getElementById('route-btn') ? document.getElementById('view-state').textContent : ''"
            ]).json
            return res["result"] as? String == "initial"
        }

        // Background tab stays hosted in BackgroundWebKitHostView without breaking visibility rules.
        let bgRenderer = try XCTUnwrap(bgTab.webkitRenderer)
        XCTAssertTrue(bgRenderer.isBackgroundHosted, "Agent background WebKit tab must be hosted in window")
        XCTAssertFalse(bgRenderer.isSurfaceVisible, "Background-hosted tab must never report isSurfaceVisible")
        XCTAssertNotNil(bgRenderer.webView.window, "Background-hosted WebView must be window-attached")
        XCTAssertTrue(bgRenderer.webView.superview is BackgroundWebKitHostView)
        XCTAssertNil(bgRenderer.webView.superview?.hitTest(NSPoint(x: 40, y: 40)), "Background host must not intercept clicks")

        let listing = await router.handle(method: "get-tabs", body: ["windowId": windowId]).json
        let listedTabs = try XCTUnwrap(listing["tabs"] as? [[String: Any]])
        let listedBG = try XCTUnwrap(listedTabs.first { $0["id"] as? String == bgTabID })
        XCTAssertEqual(listedBG["active"] as? Bool, false)
        XCTAssertEqual(listedBG["rendererVisibility"] as? String, "hidden")

        let bgShot = await router.handle(method: "screenshot", body: ["tabId": bgTabID]).json
        XCTAssertEqual(bgShot["success"] as? Bool, false)
        XCTAssertEqual((bgShot["error"] as? [String: Any])?["code"] as? String, "RENDERER_HIDDEN")

        // Click SPA button that pushes a new route and commits DOM via requestAnimationFrame + timer.
        let clickStart = CFAbsoluteTimeGetCurrent()
        let clicked = await router.handle(method: "click", body: [
            "tabId": bgTabID,
            "selector": "#route-btn"
        ]).json
        XCTAssertEqual(clicked["success"] as? Bool, true)

        try await waitUntil(timeout: 2.0) {
            let res = await router.handle(method: "evaluate", body: [
                "tabId": bgTabID,
                "expression": "location.pathname + '|' + document.getElementById('view-state').textContent"
            ]).json
            return res["result"] as? String == "/spa/rendered|committed-via-raf"
        }
        let renderLatencyMs = Int((CFAbsoluteTimeGetCurrent() - clickStart) * 1000)
        print("[AgentBackgroundTabTests] background SPA RAF DOM commit latency: \(renderLatencyMs)ms")
        XCTAssertLessThan(renderLatencyMs, 2000, "Background SPA RAF DOM commit took \(renderLatencyMs)ms")
        XCTAssertEqual(store.activeTabID, foregroundTab.id, "Active tab must remain untouched after background SPA click")
        XCTAssertTrue(window.firstResponder === originalFirstResponder, "Focus must stay on foreground control")

        // Memory pressure while agent lease is active must NOT hibernate the agent-targeted tab.
        store.runMemoryMaintenance(underPressure: true)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertNotNil(bgTab.webkitRenderer, "Actively agent-targeted tab must survive memory maintenance")
        let afterPressure = await router.handle(method: "evaluate", body: [
            "tabId": bgTabID,
            "expression": "location.pathname + '|' + document.getElementById('view-state').textContent"
        ]).json
        XCTAssertEqual(afterPressure["result"] as? String, "/spa/rendered|committed-via-raf")

        // Once the agent lease expires and the tab is idle, maintenance MUST detach & reclaim it.
        let extraTab = store.addTab(spec: TabSpec(selectOnCreate: false, engine: .webkit, persistent: false, dataStore: .nonPersistent()))
        extraTab.isStartPage = false
        extraTab.currentURL = "http://127.0.0.1:\(port)/second"
        _ = extraTab.renderer
        extraTab.lastActiveAt = Date().addingTimeInterval(-1)

        let expired = Date().addingTimeInterval(-(TabStore.agentActivityProtectionInterval + 60))
        bgTab.lastAgentActivityAt = expired
        bgTab.lastActiveAt = expired
        store.runMemoryMaintenance(underPressure: true)

        try await waitUntil(timeout: 2.0) { bgTab.webkitRenderer == nil }
        XCTAssertNil(bgTab.webkitRenderer, "Idle background tab must be reclaimed once agent lease expires")
        XCTAssertNil(store.agentActivityAssertion, "App Nap assertion must end when no agent lease is active")
        XCTAssertEqual(bgTab.currentURL, "http://127.0.0.1:\(port)/spa/rendered", "Reclaimed tab preserves URL")
    }

    func testEvaluatingDormantTabWaitsForRealDocumentInsteadOfAboutBlank() async throws {
        let server = try LoopbackSPAFixtureServer()
        let port = try await server.start()
        defer { server.stop() }

        let targetURL = "http://127.0.0.1:\(port)/spa"
        let secondURL = "http://127.0.0.1:\(port)/second"
        let foregroundTab = KelpieBrowser.Tab(spec: TabSpec(engine: .webkit, persistent: false, dataStore: .nonPersistent()))
        let store = TabStore(isolatedTab: foregroundTab)
        let dormantTab = store.addTab(spec: TabSpec(selectOnCreate: false, engine: .webkit, persistent: false, dataStore: .nonPersistent()))
        dormantTab.isStartPage = false
        dormantTab.currentURL = targetURL
        dormantTab.title = "SPA Fixture"
        XCTAssertNil(dormantTab.webkitRenderer, "Tab starts dormant")

        let windowId = UUID().uuidString
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        WindowRegistry.shared.register(id: windowId, window: window, tabStore: store, ownsWindowChrome: false)
        defer {
            WindowRegistry.shared.unregister(id: windowId)
            store.closeAll()
        }

        let context = HandlerContext()
        context.targetsRegisteredTabs = true
        let router = Router()
        router.handlerContext = context
        EvaluateHandler(context: context).register(on: router)
        NavigationHandler(context: context).register(on: router)
        BrowserManagementHandler(context: context, viewportState: ViewportState()).register(on: router)

        // Evaluating a dormant tab must wait for restoration and never return about:blank.
        let evaluated = await router.handle(method: "evaluate", body: [
            "tabId": dormantTab.id.uuidString,
            "expression": "location.href + '|' + (document.getElementById('view-state')?.textContent || 'missing')"
        ]).json
        XCTAssertEqual(evaluated["success"] as? Bool, true)
        XCTAssertEqual(evaluated["result"] as? String, "\(targetURL)|initial")

        // Browser-control snapshot on a dormant tab must also observe the real page, not about:blank.
        dormantTab.discardRenderers()
        XCTAssertNil(dormantTab.webkitRenderer)
        let snapshot = await router.browserControl([
            "version": 1,
            "method": "tab.snapshot",
            "tabId": dormantTab.id.uuidString,
            "params": ["maxChars": 2000, "maxElements": 50]
        ])
        XCTAssertEqual(snapshot["ok"] as? Bool, true)
        let value = try XCTUnwrap(snapshot["value"] as? [String: Any])
        XCTAssertEqual(value["url"] as? String, targetURL)

        // Navigating a dormant tab directly to a new URL must load the new URL cleanly.
        dormantTab.discardRenderers()
        let navigated = await router.handle(method: "navigate", body: [
            "tabId": dormantTab.id.uuidString,
            "url": secondURL
        ]).json
        XCTAssertEqual(navigated["success"] as? Bool, true)
        XCTAssertEqual(navigated["url"] as? String, secondURL)
    }

    func testAutomationTabKeepsHTTPNavigationsInBrowserPolicy() async throws {
        let server = try LoopbackSPAFixtureServer()
        let port = try await server.start()
        defer { server.stop() }

        XCTAssertEqual(
            WebKitWindowPolicy.allowWithoutAppLink.rawValue,
            WKNavigationActionPolicy.allow.rawValue + 2
        )

        let foregroundTab = KelpieBrowser.Tab(spec: TabSpec(engine: .webkit, persistent: false, dataStore: .nonPersistent()))
        foregroundTab.isStartPage = false
        let store = TabStore(isolatedTab: foregroundTab)
        defer { store.closeAll() }

        // Ordinary user tab defaults to standard policy (keepHTTPNavigationsInBrowser == false).
        let renderer = foregroundTab.renderer
        XCTAssertFalse(renderer.keepHTTPNavigationsInBrowser)

        // Marking agent activity enables in-browser HTTP(S) navigation policy (suppressing Universal Links).
        store.markAgentActivity(for: foregroundTab)
        XCTAssertTrue(renderer.keepHTTPNavigationsInBrowser)

        // Verify real macOS WebKit loads and follows links cleanly under allowWithoutAppLink.
        let startURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/spa"))
        renderer.load(url: startURL)
        try await waitUntil(timeout: 5.0) {
            let text = try? await renderer.evaluateJS("document.getElementById('handoff-link')?.tagName") as? String
            return text == "A"
        }
        _ = try await renderer.evaluateJS("document.getElementById('handoff-link').click()")
        try await waitUntil(timeout: 5.0) {
            let path = try? await renderer.evaluateJS("location.pathname") as? String
            return path == "/second"
        }
        let body = try await renderer.evaluateJS("document.body.textContent") as? String
        XCTAssertTrue(body?.contains("Second Page") == true)

        // Once the agent lease expires, the tab returns to standard browser navigation policy.
        foregroundTab.lastAgentActivityAt = Date().addingTimeInterval(-(TabStore.agentActivityProtectionInterval + 60))
        store.syncAgentBackgroundHosting()
        XCTAssertFalse(renderer.keepHTTPNavigationsInBrowser)
    }

    private func waitUntil(timeout: TimeInterval, _ predicate: @escaping @MainActor () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await predicate() { return }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTFail("Timed out after \(timeout)s waiting for condition")
    }
}

private final class FocusProbeView: NSView {
    override var acceptsFirstResponder: Bool { true }
}

private final class LoopbackSPAFixtureServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "kelpie.macos.bg-spa-fixture")

    init() throws {
        listener = try NWListener(using: .tcp, on: .any)
    }

    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, Error>) in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let port = self.listener.port?.rawValue {
                        continuation.resume(returning: port)
                    } else {
                        continuation.resume(throwing: NSError(domain: "KelpieSPAFixture", code: 1))
                    }
                case .failed(let error):
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { return }
                connection.start(queue: self.queue)
                connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, error in
                    guard error == nil else { connection.cancel(); return }
                    let requestText = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                    let firstLine = requestText.split(separator: "\r\n").first ?? ""
                    let path = firstLine.split(separator: " ").dropFirst().first.map(String.init) ?? "/spa"
                    let html = path.hasPrefix("/second") ? Self.secondHTML : Self.spaHTML
                    let body = Data(html.utf8)
                    var response = Data(
                        "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8
                    )
                    response.append(body)
                    connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener.cancel()
    }

    private static let spaHTML = """
    <!doctype html>
    <html>
    <head><title>SPA Fixture</title></head>
    <body>
      <div id="view-state">initial</div>
      <button id="route-btn">Navigate SPA</button>
      <a id="handoff-link" href="/second">Tenant Handoff</a>
      <script>
        document.getElementById('route-btn').addEventListener('click', () => {
          history.pushState({}, '', '/spa/rendered');
          setTimeout(() => {
            requestAnimationFrame(() => {
              document.getElementById('view-state').textContent = 'committed-via-raf';
            });
          }, 15);
        });
      </script>
    </body>
    </html>
    """

    private static let secondHTML = """
    <!doctype html>
    <html>
    <head><title>Second Page</title></head>
    <body><main>Second Page</main></body>
    </html>
    """
}
