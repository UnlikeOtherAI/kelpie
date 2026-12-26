import AppKit
import Network
import WebKit
import XCTest
@testable import KelpieBrowser

@MainActor
final class PopupMCPControlTests: XCTestCase {
    private var registeredWindowIDs: [String] = []
    private var openStores: [TabStore] = []
    private var openWindows: [NSWindow] = []

    override func tearDown() async throws {
        for id in registeredWindowIDs {
            WindowRegistry.shared.unregister(id: id)
        }
        registeredWindowIDs = []
        for store in openStores {
            store.closeAll()
        }
        openStores = []
        for window in openWindows {
            window.orderOut(nil)
            window.close()
        }
        openWindows = []
    }

    func testPopupTabLifecycleAndNewTabRoutingThroughMCPAndHTTP() async throws {
        let (mainWindowId, mainStore, opener, router) = try await makeRegisteredMainWindow()
        let openerView = opener.renderer.webView

        _ = try await openerView.evaluateJavaScript(
            "window.popup = window.open('about:blank', 'oauth-popup', 'width=480,height=640'); 0"
        )
        let popupEntry = try await waitForPopupEntry(for: opener.id)
        let popupTab = try XCTUnwrap(popupEntry.tabStore.activeTab)
        let popupTabId = popupTab.id.uuidString

        XCTAssertTrue(popupEntry.isPopupWindow)
        XCTAssertTrue(popupTab.isPopup)
        XCTAssertEqual(popupTab.openerTabID, opener.id)
        XCTAssertFalse(popupTab.isStartPage)

        // get-tabs returns multi-window response containing both main window and popup window.
        let expectedVisibility = popupEntry.tabStore.isActiveSurfaceVisible ? "visible" : "hidden"
        XCTAssertEqual(popupEntry.window?.isVisible, true)
        XCTAssertFalse(popupTab.renderer.isBackgroundHosted)
        XCTAssertFalse(popupTab.renderer.webView.isHiddenOrHasHiddenAncestor)
        XCTAssertFalse(popupTab.renderer.webView.bounds.isEmpty)
        let getTabs = await router.handle(method: "get-tabs", body: [:]).json
        XCTAssertEqual(getTabs["success"] as? Bool, true)
        let windows = try XCTUnwrap(getTabs["windows"] as? [[String: Any]])
        let allHTTPTabs = windows.flatMap { $0["tabs"] as? [[String: Any]] ?? [] }
        let openerPayload = try XCTUnwrap(allHTTPTabs.first { $0["id"] as? String == opener.id.uuidString })
        XCTAssertNil(openerPayload["isPopup"], "Ordinary tabs must omit isPopup")
        XCTAssertNil(openerPayload["openerTabId"], "Ordinary tabs must omit openerTabId")
        let popupHTTPPayload = try XCTUnwrap(allHTTPTabs.first { $0["id"] as? String == popupTabId })
        XCTAssertEqual(popupHTTPPayload["isPopup"] as? Bool, true)
        XCTAssertEqual(popupHTTPPayload["openerTabId"] as? String, opener.id.uuidString)
        XCTAssertEqual(popupHTTPPayload["windowId"] as? String, popupEntry.id)
        XCTAssertEqual(popupHTTPPayload["rendererVisibility"] as? String, expectedVisibility)

        // tabs.list via MCP / BrowserControlGateway includes the popup with metadata.
        let listed = await router.browserControl(["version": 1, "method": "tabs.list", "params": [:]])
        XCTAssertEqual(listed["ok"] as? Bool, true)
        let mcpTabs = try XCTUnwrap(listed["value"] as? [[String: Any]])
        let popupMCPPayload = try XCTUnwrap(mcpTabs.first { $0["id"] as? String == popupTabId })
        XCTAssertEqual(popupMCPPayload["isPopup"] as? Bool, true)
        XCTAssertEqual(popupMCPPayload["openerTabId"] as? String, opener.id.uuidString)
        XCTAssertEqual(popupMCPPayload["windowId"] as? String, popupEntry.id)
        XCTAssertEqual(popupMCPPayload["rendererVisibility"] as? String, expectedVisibility)

        // tabs.select and switch-tab succeed on the popup tabId and keep it visible.
        let selected = await router.browserControl([
            "version": 1,
            "method": "tabs.select",
            "tabId": popupTabId,
            "params": [:]
        ])
        XCTAssertEqual(selected["ok"] as? Bool, true)
        let switched = await router.handle(method: "switch-tab", body: ["tabId": popupTabId]).json
        XCTAssertEqual(switched["success"] as? Bool, true)
        XCTAssertEqual(switched["windowId"] as? String, popupEntry.id)
        XCTAssertEqual(popupEntry.window?.isVisible, true)

        // tabs.new and new-tab without windowId while popup is key open tabs in the main host window.
        let tabsNew = await router.browserControl(["version": 1, "method": "tabs.new", "params": [:]])
        XCTAssertEqual(tabsNew["ok"] as? Bool, true, "tabs.new must not fail while a popup is key: \(tabsNew)")
        let newTabPayload = try XCTUnwrap(tabsNew["value"] as? [String: Any])
        XCTAssertEqual(newTabPayload["windowId"] as? String, mainWindowId)
        XCTAssertEqual(mainStore.tabs.count, 2)
        XCTAssertEqual(popupEntry.tabStore.tabs.count, 1)

        let httpNewTab = await router.handle(method: "new-tab", body: [:]).json
        XCTAssertEqual(httpNewTab["success"] as? Bool, true)
        XCTAssertEqual(httpNewTab["windowId"] as? String, mainWindowId)
        XCTAssertEqual(mainStore.tabs.count, 3)
        XCTAssertEqual(popupEntry.tabStore.tabs.count, 1)

        // tabs.close closes ONLY the popup window and leaves the opener untouched.
        let closed = await router.browserControl([
            "version": 1,
            "method": "tabs.close",
            "tabId": popupTabId,
            "params": [:]
        ])
        XCTAssertEqual(closed["ok"] as? Bool, true)
        try await waitFor { WindowRegistry.shared.entry(for: popupEntry.id) == nil }
        XCTAssertNil(WindowRegistry.shared.entry(containingTabId: popupTab.id))
        XCTAssertTrue(mainStore.tabs.contains { $0.id == opener.id })
        XCTAssertEqual(mainStore.tabs.count, 3)
    }

    func testPopupSupportsSnapshotClickTypeGotoScreenshotEvaluateAndDialogs() async throws {
        let (_, _, opener, router) = try await makeRegisteredMainWindow()
        let openerView = opener.renderer.webView

        let fixtureServer = try LoopbackPopupFixture(html: Self.popupFixtureHTML)
        let port = try await fixtureServer.start()
        defer { fixtureServer.stop() }

        _ = try await openerView.evaluateJavaScript(
            "window.popup = window.open('about:blank', 'oauth-control', 'width=500,height=640'); 0"
        )
        let popupEntry = try await waitForPopupEntry(for: opener.id)
        let popupTab = try XCTUnwrap(popupEntry.tabStore.activeTab)
        let popupTabId = popupTab.id.uuidString
        let popupView = popupTab.renderer.webView

        // tab.goto navigates the popup to the loopback OAuth fixture page.
        let gotoURL = "http://127.0.0.1:\(port)/oauth"
        let gotoResult = await router.browserControl([
            "version": 1,
            "method": "tab.goto",
            "tabId": popupTabId,
            "params": ["url": gotoURL]
        ])
        XCTAssertEqual(gotoResult["ok"] as? Bool, true, "tab.goto failed: \(gotoResult)")
        try await waitFor {
            (try? await popupView.evaluateJavaScript("!!document.getElementById('approve')")) as? Bool == true
        }

        // tab.snapshot observes interactive elements in the popup.
        let snapshot = await router.browserControl([
            "version": 1,
            "method": "tab.snapshot",
            "tabId": popupTabId,
            "params": ["maxChars": 4000, "maxElements": 50]
        ])
        XCTAssertEqual(snapshot["ok"] as? Bool, true, "tab.snapshot failed: \(snapshot)")
        let snapshotValue = try XCTUnwrap(snapshot["value"] as? [String: Any])
        let elements = try XCTUnwrap(snapshotValue["elements"] as? [[String: Any]])
        let emailRef = try XCTUnwrap(elements.first { $0["name"] as? String == "Email" }?["ref"] as? String)
        let approveRef = try XCTUnwrap(elements.first { $0["name"] as? String == "Approve" }?["ref"] as? String)

        // tab.type enters text into the popup input.
        let typed = await router.browserControl([
            "version": 1,
            "method": "tab.type",
            "tabId": popupTabId,
            "params": ["ref": emailRef, "text": "user@example.test"]
        ])
        XCTAssertEqual(typed["ok"] as? Bool, true)

        // Re-snapshot after mutation and click Approve via tab.click.
        let postTypeSnapshot = await router.browserControl([
            "version": 1,
            "method": "tab.snapshot",
            "tabId": popupTabId,
            "params": ["maxChars": 4000, "maxElements": 50]
        ])
        let postTypeElements = try XCTUnwrap((postTypeSnapshot["value"] as? [String: Any])?["elements"] as? [[String: Any]])
        let freshApproveRef = try XCTUnwrap(
            postTypeElements.first { $0["name"] as? String == "Approve" }?["ref"] as? String
        )
        XCTAssertNotEqual(approveRef, freshApproveRef)
        let clicked = await router.browserControl([
            "version": 1,
            "method": "tab.click",
            "tabId": popupTabId,
            "params": ["ref": freshApproveRef]
        ])
        XCTAssertEqual(clicked["ok"] as? Bool, true)

        // evaluate reads popup DOM state via HTTP / MCP.
        let evaluated = await router.handle(
            method: "evaluate",
            body: ["tabId": popupTabId, "expression": "JSON.stringify({email: document.getElementById('email').value, approved: window.approvedCount})"]
        ).json
        XCTAssertEqual(evaluated["success"] as? Bool, true)
        let evaluatedJSON = try XCTUnwrap(evaluated["result"] as? String)
        XCTAssertTrue(evaluatedJSON.contains("user@example.test"), evaluatedJSON)
        XCTAssertTrue(evaluatedJSON.contains("\"approved\":1"), evaluatedJSON)

        // tab.screenshot captures a valid PNG image from the popup window when WindowServer
        // reports the surface visible; on locked/headless hosts it enforces RENDERER_HIDDEN
        // while the popup renderer itself still produces a snapshot image.
        let screenshot = await router.browserControl([
            "version": 1,
            "method": "tab.screenshot",
            "tabId": popupTabId,
            "params": [:]
        ])
        if popupEntry.tabStore.isActiveSurfaceVisible {
            XCTAssertEqual(screenshot["ok"] as? Bool, true, "tab.screenshot failed: \(screenshot)")
            let screenshotValue = try XCTUnwrap(screenshot["value"] as? [String: Any])
            let imageBase64 = try XCTUnwrap(screenshotValue["data"] as? String)
            XCTAssertNotNil(Data(base64Encoded: imageBase64))
        } else {
            XCTAssertEqual(screenshot["ok"] as? Bool, false)
            XCTAssertEqual((screenshot["error"] as? [String: Any])?["code"] as? String, "RENDERER_HIDDEN")
            let directSnapshot = try await popupTab.renderer.takeSnapshot()
            XCTAssertGreaterThan(directSnapshot.size.width, 0)
            XCTAssertGreaterThan(directSnapshot.size.height, 0)
        }

        // JavaScript dialogs (get-dialog / handle-dialog) route to the popup renderer.
        _ = try await popupView.evaluateJavaScript("setTimeout(() => { window.confirmResult = confirm('Allow sign-in?'); }, 10); 0")
        try await waitFor { popupTab.renderer.dialogState.current != nil }
        let dialog = await router.handle(method: "get-dialog", body: ["tabId": popupTabId]).json
        XCTAssertEqual(dialog["success"] as? Bool, true)
        XCTAssertEqual(dialog["showing"] as? Bool, true)
        let dialogInfo = try XCTUnwrap(dialog["dialog"] as? [String: Any])
        XCTAssertEqual(dialogInfo["type"] as? String, "confirm")
        XCTAssertEqual(dialogInfo["message"] as? String, "Allow sign-in?")

        let handled = await router.handle(
            method: "handle-dialog",
            body: ["tabId": popupTabId, "action": "accept"]
        ).json
        XCTAssertEqual(handled["success"] as? Bool, true)
        try await waitFor {
            (try? await popupView.evaluateJavaScript("window.confirmResult")) as? Bool == true
        }

        // Clean up popup via close-tab HTTP endpoint.
        let closed = await router.handle(method: "close-tab", body: ["tabId": popupTabId]).json
        XCTAssertEqual(closed["success"] as? Bool, true)
        try await waitFor { WindowRegistry.shared.entry(for: popupEntry.id) == nil }
    }

    func testSetRendererRejectsPopupTabWithoutMutatingEngine() async throws {
        let (_, _, opener, router) = try await makeRegisteredMainWindow()
        let openerView = opener.renderer.webView

        _ = try await openerView.evaluateJavaScript(
            "window.popup = window.open('about:blank', 'fixed-engine-popup', 'width=440,height=600'); 0"
        )
        let popupEntry = try await waitForPopupEntry(for: opener.id)
        let popupTab = try XCTUnwrap(popupEntry.tabStore.activeTab)
        let popupTabId = popupTab.id.uuidString

        #if !KELPIE_WEBKIT_ONLY
        let targetEngine = "chromium"
        #else
        let targetEngine = "webkit"
        #endif
        let response = await router.handle(
            method: "set-renderer",
            body: ["tabId": popupTabId, "engine": targetEngine]
        ).json
        XCTAssertEqual(response["success"] as? Bool, false)
        XCTAssertEqual((response["error"] as? [String: Any])?["code"] as? String, "UNSUPPORTED")
        XCTAssertEqual(popupTab.engine, .webkit, "Popup tab engine must remain unchanged")

        // Verify startAsPage popup spec creates a non-start-page tab even without pageRenderer.
        let chromiumStylePopupSpec = TabSpec(
            partition: opener.partition,
            persistent: false,
            isPopup: true,
            openerTabID: opener.id,
            startAsPage: true
        )
        let syntheticPopup = KelpieBrowser.Tab(spec: chromiumStylePopupSpec)
        XCTAssertTrue(syntheticPopup.isPopup)
        XCTAssertEqual(syntheticPopup.openerTabID, opener.id)
        XCTAssertFalse(syntheticPopup.isStartPage)
    }

    func testPopupAndOpenerSurviveMemoryMaintenanceUnderPressure() async throws {
        let (_, store, opener, _) = try await makeRegisteredMainWindow()
        _ = try await opener.renderer.webView.evaluateJavaScript(
            "window.oauthWin = window.open('about:blank', 'oauth-mem', 'width=440,height=560'); true"
        )
        let popupEntry = try await waitForPopupEntry(for: opener.id)
        let popupTab = try XCTUnwrap(popupEntry.tabStore.activeTab)

        // Move opener to background past the discard threshold and add extra warm tabs.
        let second = store.addTab(spec: TabSpec(selectOnCreate: true, dataStore: .nonPersistent()))
        let third = store.addTab(spec: TabSpec(selectOnCreate: true, dataStore: .nonPersistent()))
        opener.lastActiveAt = Date(timeIntervalSinceNow: -600)
        opener.lastAgentActivityAt = nil
        popupTab.lastActiveAt = Date(timeIntervalSinceNow: -600)
        popupTab.lastAgentActivityAt = nil
        XCTAssertNotEqual(store.activeTabID, opener.id)
        XCTAssertEqual(store.activeTabID, third.id)
        XCTAssertNotNil(second)

        store.runMemoryMaintenance(underPressure: true)
        popupEntry.tabStore.runMemoryMaintenance(underPressure: true)
        try await Task.sleep(for: .milliseconds(150))

        XCTAssertTrue(opener.hasLiveRenderer, "Opener tab with an active pop-up must not be retired")
        XCTAssertTrue(popupTab.hasLiveRenderer, "Open pop-up tab must not be retired")
        XCTAssertNotNil(WindowRegistry.shared.entry(for: popupEntry.id))
    }

    // MARK: - Helpers

    private func makeRegisteredMainWindow() async throws -> (String, TabStore, KelpieBrowser.Tab, Router) {
        let partition = "popup-mcp-\(UUID().uuidString.prefix(8))"
        let opener = KelpieBrowser.Tab(
            spec: TabSpec(partition: partition, persistent: false, dataStore: .nonPersistent())
        )
        opener.isStartPage = false
        let store = TabStore(isolatedTab: opener)
        openStores.append(store)

        let windowId = UUID().uuidString
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 540),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = opener.renderer.webView
        window.makeKeyAndOrderFront(nil)
        openWindows.append(window)

        WindowRegistry.shared.register(id: windowId, window: window, tabStore: store, isPopupWindow: false)
        WindowRegistry.shared.installCallbacks(
            for: windowId,
            callbacks: WindowRegistry.Callbacks(
                onNewTab: { spec in store.addTab(spec: spec) },
                onSwitchTab: { id in store.selectTab(id: id) },
                onCloseTab: { id in store.closeTab(id: id) },
                onWillLoad: {}
            )
        )
        registeredWindowIDs.append(windowId)

        let context = HandlerContext()
        context.targetsRegisteredTabs = true
        let router = Router()
        router.handlerContext = context
        context.browserRouter = router
        let rendererState = RendererState()
        rendererState.activeEngine = .webkit

        BrowserManagementHandler(context: context, viewportState: ViewportState()).register(on: router)
        InteractionHandler(context: context).register(on: router)
        NavigationHandler(context: context).register(on: router)
        ScreenshotHandler(context: context).register(on: router)
        EvaluateHandler(context: context).register(on: router)
        LLMHandler(context: context).register(on: router)
        RendererHandler(
            context: context,
            rendererState: rendererState,
            onSwitch: { _ in },
            onSwitchTab: { tab, tabStore, engine in tabStore.setEngine(engine, for: tab) }
        ).register(on: router)

        opener.renderer.webView.loadHTMLString(
            "<title>Opener</title><script>window.ready = true;</script>",
            baseURL: URL(string: "https://opener.fixture.test")
        )
        try await waitFor {
            (try? await opener.renderer.webView.evaluateJavaScript("window.ready === true")) as? Bool == true
        }
        return (windowId, store, opener, router)
    }

    private func waitForPopupEntry(for openerID: UUID) async throws -> WindowRegistry.Entry {
        try await waitFor {
            WindowRegistry.shared.allEntries().contains {
                $0.isPopupWindow && $0.tabStore.activeTab?.openerTabID == openerID
            }
        }
        let entry = try XCTUnwrap(
            WindowRegistry.shared.allEntries().first {
                $0.isPopupWindow && $0.tabStore.activeTab?.openerTabID == openerID
            }
        )
        entry.window?.orderFrontRegardless()
        return entry
    }

    private func waitFor(_ condition: () async -> Bool) async throws {
        for _ in 0..<160 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("Timed out waiting for popup condition")
    }

    private static let popupFixtureHTML = """
    <!doctype html>
    <title>Sign in</title>
    <body style="font:18px system-ui;padding:24px">
      <h1>OAuth Sign In</h1>
      <label>Email <input id="email" type="text" value=""></label>
      <button id="approve">Approve</button>
      <script>
        window.approvedCount = 0;
        document.getElementById('approve').addEventListener('click', () => {
          window.approvedCount += 1;
        });
      </script>
    </body>
    """
}

private final class LoopbackPopupFixture: @unchecked Sendable {
    private let html: String
    private let listener: NWListener
    private let queue = DispatchQueue(label: "kelpie.macos.popup-control-fixture")

    init(html: String) throws {
        self.html = html
        listener = try NWListener(using: .tcp, on: .any)
    }

    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            var resumed = false
            listener.stateUpdateHandler = { state in
                guard !resumed else { return }
                switch state {
                case .ready:
                    resumed = true
                    guard let port = self.listener.port?.rawValue else {
                        continuation.resume(throwing: NSError(domain: "KelpiePopupFixture", code: 1))
                        return
                    }
                    continuation.resume(returning: port)
                case .failed(let error):
                    resumed = true
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { return }
                connection.start(queue: self.queue)
                connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, error in
                    guard error == nil else { connection.cancel(); return }
                    let body = Data(self.html.utf8)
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
}
