import AppKit
import WebKit
import XCTest
@testable import KelpieBrowser

@MainActor
final class PerTabEngineTests: XCTestCase {
    func testNewTabEngineDefaultsToStoreAndSupportsPerTabOverride() async {
        let windowId = UUID().uuidString
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        let store = TabStore(isolatedTab: Tab(spec: TabSpec(engine: .webkit, persistent: false, dataStore: .nonPersistent())))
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
        defer { WindowRegistry.shared.unregister(id: windowId) }

        let context = HandlerContext()
        context.targetsRegisteredTabs = true
        let router = Router()
        router.handlerContext = context
        BrowserManagementHandler(context: context, viewportState: ViewportState()).register(on: router)

        let initialActiveId = store.activeTabID
        let invalid = await router.handle(method: "new-tab", body: ["windowId": windowId, "engine": "gecko"]).json
        XCTAssertEqual((invalid["error"] as? [String: Any])?["code"] as? String, "INVALID_PARAM")

        #if KELPIE_WEBKIT_ONLY
        let unavailable = await router.handle(method: "new-tab", body: ["windowId": windowId, "engine": "chromium"]).json
        XCTAssertEqual((unavailable["error"] as? [String: Any])?["code"] as? String, "ENGINE_UNAVAILABLE")
        XCTAssertEqual(store.tabs.count, 1)
        #else
        let opened = await router.handle(method: "new-tab", body: ["windowId": windowId, "engine": "chromium"]).json
        XCTAssertEqual(opened["success"] as? Bool, true)
        XCTAssertEqual((opened["tab"] as? [String: Any])?["engine"] as? String, "chromium")
        XCTAssertEqual(store.activeTabID, initialActiveId, "Opening a background Chromium tab must keep the user's active WebKit tab selected")
        XCTAssertEqual(store.activeTab?.engine, .webkit)

        let listed = await router.handle(method: "get-tabs", body: ["windowId": windowId]).json
        let tabs = listed["tabs"] as? [[String: Any]] ?? []
        XCTAssertEqual(tabs.count, 2)
        XCTAssertEqual(tabs.map { $0["engine"] as? String }, ["webkit", "chromium"])
        #endif
    }

    func testSetRendererWithTabIdSwitchesOnlyTargetTab() async {
        let windowId = UUID().uuidString
        let window = NSWindow()
        let first = Tab(spec: TabSpec(engine: .webkit, persistent: false, dataStore: .nonPersistent()))
        let store = TabStore(isolatedTab: first)
        let second = store.addTab(spec: TabSpec(selectOnCreate: false, engine: .webkit, persistent: false, dataStore: .nonPersistent()))
        WindowRegistry.shared.register(id: windowId, window: window, tabStore: store, ownsWindowChrome: false)
        defer { WindowRegistry.shared.unregister(id: windowId) }

        let state = RendererState()
        state.activeEngine = .webkit
        let context = HandlerContext()
        context.targetsRegisteredTabs = true
        let router = Router()
        router.handlerContext = context
        RendererHandler(
            context: context,
            rendererState: state,
            onSwitch: { _ in },
            onSwitchTab: { tab, tabStore, engine in tabStore.setEngine(engine, for: tab) }
        ).register(on: router)

        #if !KELPIE_WEBKIT_ONLY
        let response = await router.handle(method: "set-renderer", body: [
            "windowId": windowId,
            "tabId": second.id.uuidString,
            "engine": "chromium"
        ]).json
        XCTAssertEqual(response["success"] as? Bool, true)
        XCTAssertEqual(response["changed"] as? Bool, true)
        XCTAssertEqual(first.engine, .webkit, "Other tabs must stay on their existing engine")
        XCTAssertEqual(second.engine, .chromium)
        XCTAssertEqual(state.activeEngine, .webkit)
        #endif
    }

    func testRegisteredMultiTabContextRequiresExplicitTabIdAndAllowsDiagnosticsByTabId() throws {
        let windowId = UUID().uuidString
        let window = NSWindow()
        let first = Tab(spec: TabSpec(engine: .webkit, persistent: false, dataStore: .nonPersistent()))
        let store = TabStore(isolatedTab: first)
        let second = store.addTab(spec: TabSpec(selectOnCreate: false, engine: .webkit, persistent: false, dataStore: .nonPersistent()))
        WindowRegistry.shared.register(id: windowId, window: window, tabStore: store, ownsWindowChrome: false)
        defer { WindowRegistry.shared.unregister(id: windowId) }

        let context = HandlerContext()
        context.targetsRegisteredTabs = true
        context.activeEngineIsChromium = true

        XCTAssertThrowsError(try context.resolveRenderer(windowId: windowId, tabId: nil)) { error in
            guard case HandlerError.tabRequired = error else {
                XCTFail("Expected TAB_REQUIRED for multi-tab window, got \(error)")
                return
            }
        }
        // Diagnostics must resolve real tab UUIDs even when activeEngineIsChromium is true.
        let target = try context.diagnosticTarget(["windowId": windowId, "tabId": second.id.uuidString])
        XCTAssertNotNil(target)
    }

    func testSessionStorePersistsPerTabEngine() {
        let key = "sessionTabs"
        let prior = KelpieStorage.defaults.data(forKey: key)
        defer {
            if let prior { KelpieStorage.defaults.set(prior, forKey: key) } else { KelpieStorage.defaults.removeObject(forKey: key) }
        }

        let webKitTab = Tab(spec: TabSpec(engine: .webkit))
        webKitTab.isStartPage = false
        webKitTab.currentURL = "https://webkit.example/"
        #if !KELPIE_WEBKIT_ONLY
        let chromiumTab = Tab(spec: TabSpec(engine: .chromium))
        chromiumTab.isStartPage = false
        chromiumTab.currentURL = "https://chromium.example/"
        SessionStore.save(tabs: [webKitTab, chromiumTab], activeID: webKitTab.id)
        let loaded = SessionStore.load()
        XCTAssertEqual(loaded.count, 2)
        XCTAssertEqual(loaded[0].engine, "webkit")
        XCTAssertEqual(loaded[1].engine, "chromium")
        #else
        SessionStore.save(tabs: [webKitTab], activeID: webKitTab.id)
        let loaded = SessionStore.load()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded[0].engine, "webkit")
        #endif
    }

    func testReplaceWebKitRendererBindsPartitionDataStore() {
        let tab = Tab(spec: TabSpec(engine: .webkit, partition: "iso-switch", persistent: false))
        let isolated = WKWebsiteDataStore.nonPersistent()
        XCTAssertTrue(tab.renderer.websiteDataStore !== isolated)
        tab.replaceWebKitRenderer(with: isolated)
        XCTAssertTrue(tab.renderer.websiteDataStore === isolated)
        XCTAssertEqual(tab.renderer.partition, "iso-switch")
        XCTAssertEqual(tab.renderer.downloadTabId, tab.id.uuidString)
    }
}
