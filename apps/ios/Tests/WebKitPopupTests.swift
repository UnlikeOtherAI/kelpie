import Network
import UIKit
import WebKit
import XCTest
@testable import KelpieBrowser

@MainActor
final class WebKitPopupTests: XCTestCase {
    func testSignInHandoffPresentsNewContextAndReturnsResult() async throws {
        let configuration = WKWebViewConfiguration()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        configuration.websiteDataStore = .nonPersistent()
        let opener = WKWebView(frame: .zero, configuration: configuration)
        let store = TabStore(isolatedTab: BrowserTab(webView: opener, isStartPage: false, recordsHistory: false))
        let coordinator = TabWebViewContainer.Coordinator(
            tabStore: store,
            browserState: BrowserState(),
            handlerContext: nil,
            onScrollDirectionChange: { _ in },
            onWebViewReady: { _ in }
        )
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        coordinator.install(webView: opener, in: root.view)
        defer { window.isHidden = true }

        opener.loadHTMLString("""
            <title>Original page</title>
            <button onclick="window.postMessage('open', '*')">Sign in</button>
            <script>
            window.addEventListener('message', event => {
                if (event.data === 'open') window.child = window.open('about:blank', 'sign-in', 'width=480,height=640');
                else document.title = event.data;
            });
            </script>
            """, baseURL: URL(string: "https://fixture.test"))
        try await waitFor { opener.title == "Original page" }
        _ = try await opener.evaluateJavaScript("document.querySelector('button').click()")
        try await waitFor { root.presentedViewController != nil }

        let navigation = try XCTUnwrap(root.presentedViewController as? UINavigationController)
        let popup = try XCTUnwrap(navigation.topViewController as? WKPopupViewController)
        XCTAssertEqual(opener.title, "Original page")
        XCTAssertTrue(popup.webView.configuration.websiteDataStore === configuration.websiteDataStore)
        let connected = try await opener.evaluateJavaScript("!!window.child && !window.child.closed") as? Bool
        XCTAssertEqual(connected, true)
        _ = try await popup.webView.evaluateJavaScript("window.opener.postMessage('Signed in', '*'); window.close();")
        try await waitFor { root.presentedViewController == nil && opener.title == "Signed in" }
        XCTAssertEqual(store.tabs.count, 1)
    }

    func testNewWindowLinksOpenSelectedTabsAndKeepTheEngineOpener() async throws {
        let configuration = WKWebViewConfiguration()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        configuration.websiteDataStore = .nonPersistent()
        let opener = WKWebView(frame: .zero, configuration: configuration)
        let store = TabStore(isolatedTab: BrowserTab(webView: opener, isStartPage: false, recordsHistory: false, partition: "work"))
        let coordinator = TabWebViewContainer.Coordinator(
            tabStore: store,
            browserState: BrowserState(),
            handlerContext: nil,
            onScrollDirectionChange: { _ in },
            onWebViewReady: { _ in }
        )
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        coordinator.install(webView: opener, in: root.view)
        defer { window.isHidden = true }

        opener.loadHTMLString("""
            <title>Workspaces</title>
            <a id="link" href="about:blank" target="_blank">Workspace</a>
            """, baseURL: URL(string: "https://fixture.test"))
        try await waitFor { opener.title == "Workspaces" }

        _ = try await opener.evaluateJavaScript("document.getElementById('link').click()")
        try await waitFor { store.tabs.count == 2 }
        let linked = try XCTUnwrap(store.tabs.last)
        XCTAssertEqual(store.activeBrowserTabID, linked.id)
        XCTAssertEqual(linked.partition, "work")
        XCTAssertFalse(linked.isStartPage)
        XCTAssertNil(root.presentedViewController, "A plain link must not present a pop-up")
        XCTAssertTrue(linked.webView.configuration.websiteDataStore === configuration.websiteDataStore)

        _ = try await opener.evaluateJavaScript("window.child = window.open('about:blank'); 0")
        try await waitFor { store.tabs.count == 3 }
        let child = try XCTUnwrap(store.tabs.last).webView
        let hasOpener = try await child.evaluateJavaScript("window.opener !== null") as? Bool
        XCTAssertEqual(hasOpener, true)

        _ = try await opener.evaluateJavaScript("window.child.close(); 0")
        try await waitFor { store.tabs.count == 2 }
    }

    func testAppLinkAsksOnceWithoutActivation() {
        XCTAssertTrue(WebKitWindowPolicy.opensExternalApp(URL(string: "slack://open")!, in: WKWebViewConfiguration()))
        XCTAssertFalse(WebKitWindowPolicy.opensExternalApp(URL(string: "https://slack.com")!, in: WKWebViewConfiguration()))
        ExternalAppAllowance.lastUserInput = nil
        let allowance = ExternalAppAllowance.of(WKWebView())
        XCTAssertTrue(allowance.permits(userActivated: false))
        XCTAssertFalse(allowance.permits(userActivated: false))
        XCTAssertTrue(allowance.permits(userActivated: true))
    }

    func testPopupIsTrackedExposedAndControllableViaGatewayAndRouter() async throws {
        let context = HandlerContext()
        let router = Router()
        router.handlerContext = context
        context.browserRouter = router

        let configuration = WKWebViewConfiguration()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        configuration.websiteDataStore = .nonPersistent()
        let opener = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: configuration)
        let mainTab = BrowserTab(webView: opener, isStartPage: false, recordsHistory: false)
        let store = TabStore(isolatedTab: mainTab, handlerContext: context)
        context.tabStore = store
        context.webView = opener

        NavigationHandler(context: context).register(on: router)
        InteractionHandler(context: context).register(on: router)
        EvaluateHandler(context: context).register(on: router)
        ScreenshotHandler(context: context).register(on: router)
        ConsoleHandler(context: context).register(on: router)
        BrowserManagementHandler(context: context).register(on: router)

        let coordinator = TabWebViewContainer.Coordinator(
            tabStore: store,
            browserState: BrowserState(),
            handlerContext: context,
            onScrollDirectionChange: { _ in },
            onWebViewReady: { _ in }
        )
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let root = UIViewController()
        root.view.frame = window.bounds
        window.rootViewController = root
        window.makeKeyAndVisible()
        coordinator.install(webView: opener, in: root.view)
        defer {
            store.closeAll()
            window.isHidden = true
        }

        let server = try LoopbackPopupFixture(html: Self.oauthFixtureHTML)
        let port = try await server.start()
        defer { server.stop() }

        opener.loadHTMLString("""
            <title>Host App</title>
            <button id="signin" onclick="window.oauth = window.open('about:blank', 'oauth', 'width=480,height=640')">Sign in</button>
            """, baseURL: URL(string: "https://host.fixture.test"))
        try await waitFor { opener.title == "Host App" }

        _ = try await opener.evaluateJavaScript("document.getElementById('signin').click()")
        try await waitFor {
            root.presentedViewController != nil &&
                root.presentedViewController?.isBeingPresented == false &&
                store.popups.count == 1
        }

        XCTAssertEqual(store.tabs.count, 1, "Pop-ups must not pollute regular UI tabs")
        let popupEntry = try XCTUnwrap(store.popups.first)
        let popupTabId = popupEntry.tab.id.uuidString
        XCTAssertEqual(popupEntry.openerTabID, mainTab.id)
        XCTAssertEqual(popupEntry.windowId, "popup-\(popupTabId)")

        // Verify get-tabs exposes the popup with metadata.
        let getTabs = await router.handle(method: "get-tabs", body: [:]).json
        XCTAssertEqual(getTabs["success"] as? Bool, true)
        XCTAssertEqual(getTabs["activeTab"] as? String, mainTab.id.uuidString)
        let listedTabs = try XCTUnwrap(getTabs["tabs"] as? [[String: Any]])
        XCTAssertEqual(listedTabs.count, 2)
        let listedPopup = try XCTUnwrap(listedTabs.first { $0["id"] as? String == popupTabId })
        XCTAssertEqual(listedPopup["isPopup"] as? Bool, true)
        XCTAssertEqual(listedPopup["openerTabId"] as? String, mainTab.id.uuidString)
        XCTAssertEqual(listedPopup["windowId"] as? String, "popup-\(popupTabId)")
        XCTAssertEqual(listedPopup["active"] as? Bool, false)

        // Verify BrowserControlGateway tabs.list also exposes the popup.
        let gatewayList = await router.browserControl(["version": 1, "method": "tabs.list", "params": [:]])
        XCTAssertEqual(gatewayList["ok"] as? Bool, true)
        let gatewayTabs = try XCTUnwrap(gatewayList["value"] as? [[String: Any]])
        let gatewayPopup = try XCTUnwrap(gatewayTabs.first { $0["id"] as? String == popupTabId })
        XCTAssertEqual(gatewayPopup["isPopup"] as? Bool, true)
        XCTAssertEqual(gatewayPopup["openerTabId"] as? String, mainTab.id.uuidString)
        XCTAssertEqual(gatewayPopup["windowId"] as? String, "popup-\(popupTabId)")

        // Navigate popup via tab.goto to loopback OAuth page.
        let goto = await router.browserControl([
            "version": 1,
            "method": "tab.goto",
            "tabId": popupTabId,
            "params": ["url": "http://127.0.0.1:\(port)/oauth"]
        ])
        XCTAssertEqual(goto["ok"] as? Bool, true, "tab.goto failed: \(goto)")
        try await waitFor {
            popupEntry.tab.webView.title == "OAuth Sign In" &&
                popupEntry.tab.webView.bounds.width > 0 &&
                popupEntry.tab.webView.bounds.height > 0
        }

        // Snapshot, type, and click inside the popup via BrowserControlGateway.
        let snapshot = await router.browserControl([
            "version": 1,
            "method": "tab.snapshot",
            "tabId": popupTabId,
            "params": ["maxChars": 4000, "maxElements": 100]
        ])
        XCTAssertEqual(snapshot["ok"] as? Bool, true, "tab.snapshot failed: \(snapshot)")
        let snapshotValue = try XCTUnwrap(snapshot["value"] as? [String: Any])
        let elements = try XCTUnwrap(snapshotValue["elements"] as? [[String: Any]])
        let emailRef = try XCTUnwrap(elements.first { $0["name"] as? String == "Email" }?["ref"] as? String)

        let typed = await router.browserControl([
            "version": 1,
            "method": "tab.type",
            "tabId": popupTabId,
            "params": ["ref": emailRef, "text": "alice@example.com"]
        ])
        XCTAssertEqual(typed["ok"] as? Bool, true, "tab.type failed: \(typed)")

        let freshSnapshot = await router.browserControl([
            "version": 1,
            "method": "tab.snapshot",
            "tabId": popupTabId,
            "params": ["maxChars": 4000, "maxElements": 100]
        ])
        XCTAssertEqual(freshSnapshot["ok"] as? Bool, true, "fresh tab.snapshot failed: \(freshSnapshot)")
        let freshValue = try XCTUnwrap(freshSnapshot["value"] as? [String: Any])
        let freshElements = try XCTUnwrap(freshValue["elements"] as? [[String: Any]])
        let freshContinueRef = try XCTUnwrap(freshElements.first { $0["name"] as? String == "Continue" }?["ref"] as? String)

        let clicked = await router.browserControl([
            "version": 1,
            "method": "tab.click",
            "tabId": popupTabId,
            "params": ["ref": freshContinueRef]
        ])
        XCTAssertEqual(clicked["ok"] as? Bool, true, "tab.click failed: \(clicked)")

        // Verify evaluate targets the popup without affecting the main tab.
        let evaluated = await router.handle(
            method: "evaluate",
            body: ["tabId": popupTabId, "expression": "window.submittedEmail"]
        ).json
        XCTAssertEqual(evaluated["success"] as? Bool, true)
        XCTAssertEqual(evaluated["result"] as? String, "alice@example.com")
        let hostTitle = await router.handle(
            method: "evaluate",
            body: ["tabId": mainTab.id.uuidString, "expression": "document.title"]
        ).json
        XCTAssertEqual(hostTitle["result"] as? String, "Host App")

        // Verify screenshot works on the popup tabId.
        let screenshot = await router.browserControl([
            "version": 1,
            "method": "tab.screenshot",
            "tabId": popupTabId,
            "params": [:]
        ])
        XCTAssertEqual(screenshot["ok"] as? Bool, true, "tab.screenshot failed: \(screenshot)")
        let imageValue = try XCTUnwrap(screenshot["value"] as? [String: Any])
        XCTAssertEqual(imageValue["type"] as? String, "image")
        let encoded = try XCTUnwrap(imageValue["data"] as? String)
        XCTAssertNotNil(Data(base64Encoded: encoded))

        // Verify console bridge is installed on the popup.
        try await waitFor {
            BrowserDiagnostics.forTarget(popupEntry.tab.webView).console.contains {
                ($0["text"] as? String)?.contains("oauth-popup-ready") == true
            }
        }
        let consoleResult = await router.handle(
            method: "get-console-messages",
            body: ["tabId": popupTabId]
        ).json
        XCTAssertEqual(consoleResult["success"] as? Bool, true)
        let messages = try XCTUnwrap(consoleResult["messages"] as? [[String: Any]])
        XCTAssertTrue(messages.contains { ($0["text"] as? String)?.contains("oauth-popup-ready") == true })

        // Verify tabs.select works on the popup while keeping main tab active.
        let selected = await router.browserControl([
            "version": 1,
            "method": "tabs.select",
            "tabId": popupTabId,
            "params": [:]
        ])
        XCTAssertEqual(selected["ok"] as? Bool, true, "tabs.select failed: \(selected)")
        XCTAssertEqual(store.activeBrowserTabID, mainTab.id)
        let canHibernateOpener = await store.canHibernateTab(mainTab)
        XCTAssertFalse(canHibernateOpener, "Opener tab with active pop-up must not be hibernated")

        // Verify tabs.close dismisses the sheet, unregisters the popup, and leaves main tab intact.
        let closed = await router.browserControl([
            "version": 1,
            "method": "tabs.close",
            "tabId": popupTabId,
            "params": [:]
        ])
        XCTAssertEqual(closed["ok"] as? Bool, true, "tabs.close failed: \(closed)")
        XCTAssertTrue(store.popups.isEmpty)
        XCTAssertEqual(store.tabs.count, 1)
        XCTAssertEqual(store.tabs.first?.id, mainTab.id)
        try await waitFor { root.presentedViewController == nil }

        let afterClose = await router.handle(
            method: "evaluate",
            body: ["tabId": popupTabId, "expression": "1"]
        ).json
        XCTAssertEqual((afterClose["error"] as? [String: Any])?["code"] as? String, "TAB_NOT_FOUND")
    }

    func testSwipeDownAndOpenerCloseUnregisterAndInvalidatePopups() async throws {
        let context = HandlerContext()
        let configuration = WKWebViewConfiguration()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        configuration.websiteDataStore = .nonPersistent()
        let opener = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: configuration)
        let mainTab = BrowserTab(webView: opener, isStartPage: false, recordsHistory: false)
        let store = TabStore(isolatedTab: mainTab, handlerContext: context)
        context.tabStore = store

        let coordinator = TabWebViewContainer.Coordinator(
            tabStore: store,
            browserState: BrowserState(),
            handlerContext: context,
            onScrollDirectionChange: { _ in },
            onWebViewReady: { _ in }
        )
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let root = UIViewController()
        root.view.frame = window.bounds
        window.rootViewController = root
        window.makeKeyAndVisible()
        coordinator.install(webView: opener, in: root.view)
        defer {
            store.closeAll()
            window.isHidden = true
        }

        // Part 1: Swipe-down dismissal via UIAdaptivePresentationControllerDelegate.
        opener.loadHTMLString("<title>Swipe Opener</title>", baseURL: URL(string: "https://swipe.fixture.test"))
        try await waitFor { opener.title == "Swipe Opener" }
        _ = try await opener.evaluateJavaScript("window.p1 = window.open('about:blank', 'p1', 'width=400,height=500'); 0")
        try await waitFor {
            root.presentedViewController != nil &&
                root.presentedViewController?.isBeingPresented == false &&
                store.popups.count == 1
        }

        let navigation = try XCTUnwrap(root.presentedViewController as? UINavigationController)
        let popup = try XCTUnwrap(navigation.topViewController as? WKPopupViewController)
        XCTAssertTrue(navigation.presentationController?.delegate === popup)

        var dialogReplies: [String?] = []
        context.dialogState.enqueue(.init(
            owner: ObjectIdentifier(popup.webView),
            type: .confirm,
            message: "Leave sign-in?",
            defaultText: nil
        ) { dialogReplies.append($0) })

        let presentationController = try XCTUnwrap(navigation.presentationController)
        popup.presentationControllerDidDismiss(presentationController)
        XCTAssertTrue(store.popups.isEmpty)
        XCTAssertEqual(dialogReplies, [nil])
        XCTAssertNil(popup.webView.uiDelegate)
        XCTAssertNil(popup.webView.navigationDelegate)
        XCTAssertEqual(store.tabs.count, 1)

        root.dismiss(animated: false)
        try await waitFor { root.presentedViewController == nil }

        // Part 2: Closing the opener tab cascade-closes its pop-up and any nested child pop-up.
        let secondTab = store.addBrowserTab(url: nil, dataStore: .nonPersistent())
        coordinator.install(webView: secondTab.webView, in: root.view)
        secondTab.webView.loadHTMLString("<title>Second Tab</title>", baseURL: URL(string: "https://second.fixture.test"))
        try await waitFor { secondTab.webView.title == "Second Tab" }

        _ = try await secondTab.webView.evaluateJavaScript("window.p2 = window.open('about:blank', 'p2', 'width=400,height=500'); 0")
        try await waitFor {
            root.presentedViewController != nil &&
                root.presentedViewController?.isBeingPresented == false &&
                store.popups.count == 1
        }
        let parentPopup = try XCTUnwrap(store.popups.first)
        XCTAssertEqual(parentPopup.openerTabID, secondTab.id)
        let parentWebView = parentPopup.tab.webView

        _ = try await parentWebView.evaluateJavaScript("window.nested = window.open('about:blank', 'nested', 'width=320,height=420'); 0")
        try await waitFor {
            store.popups.count == 2 &&
                root.presentedViewController?.presentedViewController?.isBeingPresented == false
        }
        let childPopup = try XCTUnwrap(store.popups.last)
        XCTAssertEqual(childPopup.openerTabID, parentPopup.tab.id)
        let childWebView = childPopup.tab.webView

        store.closeBrowserTab(id: secondTab.id)
        XCTAssertTrue(store.popups.isEmpty)
        XCTAssertNil(parentPopup.tab.liveWebView)
        XCTAssertNil(childPopup.tab.liveWebView)
        XCTAssertNil(parentWebView.uiDelegate)
        XCTAssertNil(childWebView.uiDelegate)
        XCTAssertEqual(store.tabs.count, 1)
        try await waitFor { root.presentedViewController == nil }
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<100 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("Timed out waiting for the pop-up flow")
    }

    private static let oauthFixtureHTML = """
    <!doctype html><meta name="viewport" content="width=device-width">
    <title>OAuth Sign In</title>
    <body style="font:18px system-ui;padding:16px">
      <h1>Sign in with Provider</h1>
      <label>Email<input id="email" type="email"></label>
      <button id="continue">Continue</button>
      <script>
        console.log('oauth-popup-ready');
        document.getElementById('continue').addEventListener('click', () => {
          window.submittedEmail = document.getElementById('email').value;
        });
      </script>
    </body>
    """
}

private final class LoopbackPopupFixture: @unchecked Sendable {
    private let html: String
    private let listener: NWListener
    private let queue = DispatchQueue(label: "kelpie.ios.popup-fixture")

    init(html: String) throws {
        self.html = html
        listener = try NWListener(using: .tcp, on: .any)
    }

    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, Error>) in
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
                    var response = Data("HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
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
