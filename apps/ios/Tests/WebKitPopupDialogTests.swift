import UIKit
import WebKit
import XCTest
@testable import KelpieBrowser

@MainActor
final class WebKitPopupDialogTests: XCTestCase {
    func testUnleasedPopupCompletesJavaScriptDialogsImmediatelyWithoutQueueing() async throws {
        let harness = try await makeHarness()
        defer { harness.tearDown() }

        let popup = try await openPopup(from: harness)
        XCTAssertFalse(harness.store.hasActiveAgentLease(harness.openerTab))
        XCTAssertFalse(harness.store.hasActiveAgentLease(popup.tab))
        XCTAssertNil(harness.context.dialogState.autoHandler)

        let outcome = try await popup.tab.webView.evaluateJavaScript("""
            (function() {
                alert('Human notice');
                const confirmed = confirm('Continue manual sign-in?');
                const entered = prompt('Enter code', 'default');
                return JSON.stringify({ confirmed, entered });
            })()
            """) as? String
        XCTAssertEqual(outcome, #"{"confirmed":false,"entered":null}"#)
        XCTAssertNil(harness.context.dialogState.current)
    }

    func testLeasedOpenerAndPopupQueueJavaScriptDialogsForMCPControl() async throws {
        let harness = try await makeHarness()
        defer { harness.tearDown() }

        let popup = try await openPopup(from: harness)
        let popupId = popup.tab.id.uuidString

        // Opener lease queues dialogs in the pop-up for MCP get-dialog / handle-dialog.
        harness.store.markAgentActivity(for: harness.openerTab)
        _ = try await popup.tab.webView.evaluateJavaScript(
            "setTimeout(() => { window.openerLeaseConfirm = confirm('Approve via opener lease?'); }, 0); 0"
        )
        try await waitFor { harness.context.dialogState.current?.message == "Approve via opener lease?" }

        let getConfirm = await harness.router.handle(method: "get-dialog", body: ["tabId": popupId]).json
        XCTAssertEqual(getConfirm["success"] as? Bool, true)
        XCTAssertEqual(getConfirm["showing"] as? Bool, true)
        let confirmDialog = try XCTUnwrap(getConfirm["dialog"] as? [String: Any])
        XCTAssertEqual(confirmDialog["type"] as? String, "confirm")
        XCTAssertEqual(confirmDialog["message"] as? String, "Approve via opener lease?")

        let handleConfirm = await harness.router.handle(
            method: "handle-dialog",
            body: ["tabId": popupId, "action": "accept"]
        ).json
        XCTAssertEqual(handleConfirm["success"] as? Bool, true)
        try await waitFor {
            (try? await popup.tab.webView.evaluateJavaScript("window.openerLeaseConfirm")) as? Bool == true
        }

        // Clearing the opener lease and leasing only the pop-up still queues dialogs.
        harness.openerTab.lastAgentActivityAt = nil
        harness.store.markAgentActivity(for: popup.tab)
        _ = try await popup.tab.webView.evaluateJavaScript(
            "setTimeout(() => { window.popupLeasePrompt = prompt('Verification code', '000000'); }, 0); 0"
        )
        try await waitFor { harness.context.dialogState.current?.message == "Verification code" }

        let handlePrompt = await harness.router.handle(
            method: "handle-dialog",
            body: ["tabId": popupId, "action": "accept", "promptText": "654321"]
        ).json
        XCTAssertEqual(handlePrompt["success"] as? Bool, true)
        try await waitFor {
            (try? await popup.tab.webView.evaluateJavaScript("window.popupLeasePrompt")) as? String == "654321"
        }
    }

    func testAutoHandlerResolvesPopupDialogsWithoutAgentLease() async throws {
        let harness = try await makeHarness()
        defer { harness.tearDown() }

        let popup = try await openPopup(from: harness)
        XCTAssertFalse(harness.store.hasActiveAgentLease(harness.openerTab))
        XCTAssertFalse(harness.store.hasActiveAgentLease(popup.tab))

        let configured = await harness.router.handle(
            method: "set-dialog-auto-handler",
            body: ["enabled": true, "defaultAction": "accept", "promptText": "auto-token"]
        ).json
        XCTAssertEqual(configured["success"] as? Bool, true)

        let outcome = try await popup.tab.webView.evaluateJavaScript("""
            (function() {
                const confirmed = confirm('Auto confirm?');
                const entered = prompt('Auto prompt?', 'fallback');
                return JSON.stringify({ confirmed, entered });
            })()
            """) as? String
        XCTAssertEqual(outcome, #"{"confirmed":true,"entered":"auto-token"}"#)
        XCTAssertNil(harness.context.dialogState.current)
    }

    // MARK: - Helpers

    private struct Harness {
        let context: HandlerContext
        let router: Router
        let openerTab: BrowserTab
        let store: TabStore
        let coordinator: TabWebViewContainer.Coordinator
        let window: UIWindow
        let root: UIViewController

        @MainActor
        func tearDown() {
            store.closeAll()
            window.isHidden = true
        }
    }

    private func makeHarness() async throws -> Harness {
        let context = HandlerContext()
        let router = Router()
        router.handlerContext = context
        context.browserRouter = router

        let configuration = WKWebViewConfiguration()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        configuration.websiteDataStore = .nonPersistent()
        let opener = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: configuration)
        let openerTab = BrowserTab(webView: opener, isStartPage: false, recordsHistory: false)
        let store = TabStore(isolatedTab: openerTab, handlerContext: context)
        context.tabStore = store
        context.webView = opener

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

        opener.loadHTMLString("""
            <title>Dialog Opener</title>
            <button id="open" onclick="window.oauth = window.open('about:blank', 'oauth-dialog', 'width=440,height=560')">Open</button>
            """, baseURL: URL(string: "https://dialog.fixture.test"))
        try await waitFor { opener.title == "Dialog Opener" }

        return Harness(
            context: context,
            router: router,
            openerTab: openerTab,
            store: store,
            coordinator: coordinator,
            window: window,
            root: root
        )
    }

    private func openPopup(from harness: Harness) async throws -> TabStore.PopupEntry {
        _ = try await harness.openerTab.webView.evaluateJavaScript("document.getElementById('open').click(); 0")
        try await waitFor {
            harness.root.presentedViewController != nil &&
                harness.root.presentedViewController?.isBeingPresented == false &&
                harness.store.popups.count == 1
        }
        return try XCTUnwrap(harness.store.popups.first)
    }

    private func waitFor(_ condition: () async -> Bool) async throws {
        for _ in 0..<120 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("Timed out waiting for pop-up dialog condition")
    }
}
