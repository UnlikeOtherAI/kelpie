import AppKit
import XCTest
@testable import KelpieBrowser

#if !KELPIE_WEBKIT_ONLY
@_implementationOnly import KelpieChromium
@MainActor
final class CEFPopupWindowTests: XCTestCase {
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

    func testOpenChromiumPopupCreatesManagedWindowAndWindowCloseButtonUnregistersCleanly() throws {
        let (_, store, opener) = makeChromiumMainWindow(partition: "work-cef")

        let bridge = try XCTUnwrap(
            store.openChromiumPopup(
                for: opener,
                targetURL: URL(string: "http://127.0.0.1:43210/oauth"),
                suggestedSize: CGSize(width: 520, height: 640)
            )
        )
        XCTAssertEqual(bridge.currentURL(), "http://127.0.0.1:43210/oauth")

        let popupEntry = try XCTUnwrap(
            WindowRegistry.shared.allEntries().first {
                $0.isPopupWindow && $0.tabStore.activeTab?.openerTabID == opener.id
            }
        )
        let popupTab = try XCTUnwrap(popupEntry.tabStore.activeTab)
        let popupWindow = try XCTUnwrap(popupEntry.window)

        XCTAssertTrue(popupTab.isPopup)
        XCTAssertEqual(popupTab.engine, .chromium)
        XCTAssertEqual(popupTab.openerTabID, opener.id)
        XCTAssertEqual(popupTab.partition, "work-cef")
        XCTAssertFalse(popupTab.isStartPage)
        XCTAssertEqual(popupWindow.title, "http://127.0.0.1:43210")
        XCTAssertEqual(popupWindow.contentLayoutRect.width, 520, accuracy: 2)
        XCTAssertTrue(WindowRegistry.shared.openPartitionNames().contains("work-cef"))

        let closeButton = try XCTUnwrap(popupWindow.standardWindowButton(.closeButton))
        closeButton.performClick(nil)

        XCTAssertNil(WindowRegistry.shared.entry(for: popupEntry.id))
        XCTAssertNil(WindowRegistry.shared.entry(containingTabId: popupTab.id))
        XCTAssertFalse(popupWindow.isVisible)
        XCTAssertTrue(store.popups[opener.id]?.isEmpty ?? true)
        XCTAssertTrue(store.tabs.contains { $0.id == opener.id })
    }

    func testClosingOpenerCascadeClosesChromiumPopupAndOnCreatePopupCallbackWiresThrough() throws {
        let (_, store, opener) = makeChromiumMainWindow(partition: nil)
        let openerRenderer = try XCTUnwrap(store.renderer(for: opener, restoreIfDormant: false) as? CEFRenderer)
        let popupBridge = try XCTUnwrap(
            openerRenderer.onCreatePopup?(URL(string: "https://idp.example/auth"), CGSize(width: 480, height: 600))
        )
        XCTAssertEqual(popupBridge.currentURL(), "https://idp.example/auth")

        let popupEntry = try XCTUnwrap(
            WindowRegistry.shared.allEntries().first {
                $0.isPopupWindow && $0.tabStore.activeTab?.openerTabID == opener.id
            }
        )
        let popupWindow = try XCTUnwrap(popupEntry.window)
        XCTAssertEqual(popupWindow.title, "https://idp.example")

        store.closeTab(id: opener.id)

        XCTAssertNil(WindowRegistry.shared.entry(for: popupEntry.id))
        XCTAssertFalse(popupWindow.isVisible)
        XCTAssertNil(store.popups[opener.id])
    }

    private func makeChromiumMainWindow(partition: String?) -> (String, TabStore, KelpieBrowser.Tab) {
        let opener = KelpieBrowser.Tab(
            spec: TabSpec(engine: .chromium, partition: partition, persistent: false, startAsPage: true),
            defaultEngine: .chromium
        )
        let store = TabStore(isolatedTab: opener)
        openStores.append(store)

        let windowId = UUID().uuidString
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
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
        return (windowId, store, opener)
    }
}
#endif
