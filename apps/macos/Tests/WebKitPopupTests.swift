import WebKit
import XCTest
@testable import KelpieBrowser

@MainActor
final class WebKitPopupTests: XCTestCase {
    func testPopupKeepsOpenerAndPartitionAndCanSendResultBeforeClosing() async throws {
        let dataStore = WKWebsiteDataStore.nonPersistent()
        let opener = Tab(spec: TabSpec(partition: "popup-test", persistent: false, dataStore: dataStore))
        let store = TabStore(isolatedTab: opener)
        defer { store.closeAll() }
        let webView = try XCTUnwrap(opener.renderer.makeView() as? WKWebView)
        webView.loadHTMLString("""
            <button id="open">Continue</button>
            <script>
                window.result = '';
                document.querySelector('#open').onclick = () => window.postMessage('open', '*');
                window.addEventListener('message', event => {
                    if (event.data === 'open') window.child = window.open('about:blank', 'sign-in', 'width=480,height=640');
                    else window.result = event.data;
                });
            </script>
            """, baseURL: URL(string: "https://fixture.test"))
        try await waitFor { (try? await webView.evaluateJavaScript("window.result")) as? String == "" }
        XCTAssertEqual(store.tabs.count, 1)

        _ = try await webView.evaluateJavaScript("document.getElementById('open').click()")
        try await waitFor { (try? await webView.evaluateJavaScript("!!window.child")) as? Bool == true }
        let entry = try XCTUnwrap(WindowRegistry.shared.allEntries().first {
            $0.tabStore.activeTab?.partition == opener.partition
        }, "The click should open a separate window")
        XCTAssertTrue(entry.window?.isVisible == true)
        XCTAssertNil(webView.window)
        XCTAssertEqual(store.tabs.count, 1)
        XCTAssertEqual(store.activeTabID, opener.id)
        let popup = try XCTUnwrap(entry.tabStore.activeTab)
        XCTAssertEqual(popup.partition, opener.partition)
        XCTAssertFalse(popup.persistent)
        XCTAssertFalse(popup.isStartPage)
        let popupView = try XCTUnwrap(popup.renderer.makeView() as? WKWebView)
        XCTAssertTrue(popupView.configuration.websiteDataStore === dataStore)
        XCTAssertFalse(popupView.configuration.userContentController === webView.configuration.userContentController)
        let openerKnowsPopup = try await webView.evaluateJavaScript("!!window.child && !window.child.closed") as? Bool
        XCTAssertEqual(openerKnowsPopup, true)

        _ = try await popupView.evaluateJavaScript("window.opener.postMessage('signed-in', '*'); window.close();")
        try await waitFor { WindowRegistry.shared.entry(for: entry.id) == nil }
        try await waitFor { (try? await webView.evaluateJavaScript("window.result")) as? String == "signed-in" }
        XCTAssertEqual(store.tabs.count, 1)
    }

    func testClosingOrDeletingOpenerReleasesTemporaryPopupSession() async throws {
        for delete in [false, true] {
            let id = "popup-\(UUID().uuidString)"
            let registry = PartitionRegistry.shared
            let resolved = try registry.resolve(id: id, persistent: nil)
            let opener = Tab(spec: TabSpec(partition: id, persistent: resolved.persistent, dataStore: resolved.dataStore))
            let store = TabStore(isolatedTab: opener)
            let windows = WindowRegistry.shared
            windows.register(id: id, window: nil, tabStore: store)
            windows.installCallbacks(for: id, callbacks: .init(
                onNewTab: { store.addTab(spec: $0) }, onSwitchTab: { store.selectTab(id: $0) },
                onCloseTab: { store.closeTab(id: $0) }, onWillLoad: {}
            ))
            defer {
                store.closeAll()
                windows.unregister(id: id)
            }

            let view = opener.renderer.webView
            view.loadHTMLString("<script>window.ready = true</script>", baseURL: URL(string: "https://fixture.test"))
            try await waitFor { (try? await view.evaluateJavaScript("window.ready === true")) as? Bool == true }
            _ = try await view.evaluateJavaScript("window.open('about:blank', 'sign-in', 'width=480,height=640'); 0")
            try await waitFor { registry.tabCount(for: id) == 2 }
            if delete {
                let handler = BrowserManagementHandler(context: HandlerContext(), viewportState: ViewportState())
                let result = await handler.deletePartition(["id": id])
                XCTAssertEqual(result["success"] as? Bool, true)
            } else {
                store.closeAll()
            }
            XCTAssertEqual(registry.tabCount(for: id), 0)
            XCTAssertNil(registry.rebind(id: id))
        }
    }

    private func waitFor(_ condition: () async -> Bool) async throws {
        for _ in 0..<100 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("Timed out waiting for WebKit")
    }
}
