import WebKit
import XCTest
@testable import KelpieBrowser

@MainActor
final class TabMemoryEfficiencyTests: XCTestCase {
    func testStartPageAndChromiumTabsDoNotCreateWebKitEagerly() {
        let store = TabStore(isolatedTab: Tab(spec: TabSpec(engine: .webkit, persistent: false, dataStore: .nonPersistent())))
        defer { store.closeAll() }

        XCTAssertNil(store.activeTab?.webkitRenderer, "Fresh Start Page tab must not eagerly instantiate WKWebView")
        XCTAssertNil(store.activeRenderer, "Reading activeRenderer on Start Page must not materialize WKWebView")
        XCTAssertFalse(store.activeTab?.hasChatSession == true, "Tab must not allocate AIChatSession until opened")

        #if !KELPIE_WEBKIT_ONLY
        let chromiumTab = store.addTab(
            spec: TabSpec(selectOnCreate: false, engine: .chromium, persistent: false)
        )
        XCTAssertNil(chromiumTab.webkitRenderer, "Chromium tab must never allocate a hidden WKWebView")
        #endif
    }

    func testEngineSwitchRetiresOutgoingWebKitRenderer() {
        #if !KELPIE_WEBKIT_ONLY
        let tab = Tab(spec: TabSpec(engine: .webkit, persistent: false, dataStore: .nonPersistent()))
        let store = TabStore(isolatedTab: tab)
        defer { store.closeAll() }

        _ = tab.renderer
        XCTAssertNotNil(tab.webkitRenderer)
        store.setEngine(.chromium, for: tab)
        XCTAssertNil(tab.webkitRenderer, "Switching a tab to Chromium must release its WebKit renderer")
        #endif
    }

    func testMemoryMaintenanceHibernatesOlderIdleBackgroundTabs() {
        let first = Tab(spec: TabSpec(engine: .webkit, persistent: false, dataStore: .nonPersistent()))
        let store = TabStore(isolatedTab: first)
        defer { store.closeAll() }

        let second = store.addTab(spec: TabSpec(selectOnCreate: false, engine: .webkit, persistent: false, dataStore: .nonPersistent()))
        let third = store.addTab(spec: TabSpec(selectOnCreate: false, engine: .webkit, persistent: false, dataStore: .nonPersistent()))

        for (index, tab) in [first, second, third].enumerated() {
            tab.isStartPage = false
            tab.currentURL = "https://example.test/\(index)"
            tab.title = "Tab \(index)"
            _ = tab.renderer
        }

        // Make `second` recently active (kept warm) and `third` old (eligible for hibernation).
        second.lastActiveAt = Date().addingTimeInterval(-5)
        third.lastActiveAt = Date().addingTimeInterval(-60)

        store.runMemoryMaintenance(underPressure: true)

        let expectation = expectation(description: "hibernates oldest background tab")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 2.0)

        XCTAssertNotNil(first.webkitRenderer, "Active tab must remain live")
        XCTAssertNotNil(second.webkitRenderer, "Most recently used warm background tab stays hot")
        XCTAssertNil(third.webkitRenderer, "Older idle background tab must be discarded under memory pressure")
        XCTAssertEqual(third.currentURL, "https://example.test/2", "Hibernated tab preserves URL")
        XCTAssertEqual(third.title, "Tab 2", "Hibernated tab preserves title")
    }

    func testLazySessionRestoreMaterializesOnlyActiveTab() {
        let key = "sessionTabs"
        let prior = KelpieStorage.defaults.data(forKey: key)
        defer {
            if let prior { KelpieStorage.defaults.set(prior, forKey: key) } else { KelpieStorage.defaults.removeObject(forKey: key) }
        }

        let tabA = Tab(spec: TabSpec(engine: .webkit))
        tabA.isStartPage = false
        tabA.currentURL = "https://one.example/"
        tabA.title = "One"

        let tabB = Tab(spec: TabSpec(engine: .webkit))
        tabB.isStartPage = false
        tabB.currentURL = "https://two.example/"
        tabB.title = "Two"

        SessionStore.save(tabs: [tabA, tabB], activeID: tabA.id)

        let restored = TabStore(engine: .webkit)
        defer { restored.closeAll() }

        XCTAssertEqual(restored.tabs.count, 2)
        XCTAssertTrue(restored.tabs[0].hasLiveRenderer, "Active restored tab must materialize at launch")
        XCTAssertFalse(restored.tabs[1].hasLiveRenderer, "Inactive restored tab must stay dormant until selected")
        XCTAssertEqual(restored.tabs[1].currentURL, "https://two.example/")
    }
}
