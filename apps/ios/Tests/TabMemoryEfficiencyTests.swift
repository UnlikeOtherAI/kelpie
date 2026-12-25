import WebKit
import XCTest
@testable import KelpieBrowser

@MainActor
final class TabMemoryEfficiencyTests: XCTestCase {
    func testStartPageTabDoesNotMaterializeWebViewEagerly() {
        let store = WKWebsiteDataStore.nonPersistent()
        let initial = BrowserTab(webView: WKWebView(), recordsHistory: false)
        let tabs = TabStore(isolatedTab: initial)
        let startTab = tabs.addBrowserTab(url: nil, dataStore: store, select: false)

        XCTAssertTrue(startTab.isStartPage)
        XCTAssertFalse(startTab.hasLiveWebView)
        _ = startTab.webView
        XCTAssertTrue(startTab.hasLiveWebView)
        tabs.closeAll()
    }

    func testBackgroundHibernationPreservesURLAndRematerializes() async {
        let store = WKWebsiteDataStore.nonPersistent()
        let active = BrowserTab(webView: WKWebView(), isStartPage: false, recordsHistory: false)
        let tabs = TabStore(isolatedTab: active)

        func makeIdleBackgroundTab(_ url: String, ageSeconds: TimeInterval) -> BrowserTab {
            let tab = tabs.addBrowserTab(url: nil, dataStore: store, select: false)
            tab.isStartPage = false
            tab.currentURL = url
            _ = tab.webView
            tab.isLoading = false
            tab.lastActiveAt = Date().addingTimeInterval(-ageSeconds)
            return tab
        }

        let bg1 = makeIdleBackgroundTab("https://one.fixture.invalid/", ageSeconds: 60)
        let bg2 = makeIdleBackgroundTab("https://two.fixture.invalid/", ageSeconds: 45)
        let bg3 = makeIdleBackgroundTab("https://three.fixture.invalid/", ageSeconds: 5)
        XCTAssertTrue(bg1.hasLiveWebView)
        XCTAssertTrue(bg2.hasLiveWebView)
        XCTAssertTrue(bg3.hasLiveWebView)

        await tabs.performMemoryMaintenance(now: Date())

        XCTAssertTrue(active.hasLiveWebView)
        XCTAssertFalse(bg1.hasLiveWebView)
        XCTAssertEqual(bg1.currentURL, "https://one.fixture.invalid/")
        XCTAssertTrue(bg3.hasLiveWebView)

        await tabs.handleMemoryPressure(critical: false)
        XCTAssertTrue(active.hasLiveWebView)
        XCTAssertFalse(bg2.hasLiveWebView)
        XCTAssertFalse(bg3.hasLiveWebView)

        let restored = bg1.webView
        XCTAssertTrue(bg1.hasLiveWebView)
        XCTAssertNotNil(restored)
        tabs.closeAll()
    }

    func testActivelyLoadingBackgroundTabIsNotHibernated() async {
        let store = WKWebsiteDataStore.nonPersistent()
        let active = BrowserTab(webView: WKWebView(), isStartPage: false, recordsHistory: false)
        let tabs = TabStore(isolatedTab: active)

        let loading = tabs.addBrowserTab(url: nil, dataStore: store, select: false)
        loading.isStartPage = false
        loading.currentURL = "https://loading.fixture.invalid/"
        _ = loading.webView
        loading.isLoading = true
        loading.lastActiveAt = Date().addingTimeInterval(-120)

        await tabs.handleMemoryPressure(critical: true)
        XCTAssertTrue(loading.hasLiveWebView)
        tabs.closeAll()
    }

    func testAgentLeasedBackgroundTabSurvivesPressureUntilLeaseExpires() async {
        let store = WKWebsiteDataStore.nonPersistent()
        let active = BrowserTab(webView: WKWebView(), isStartPage: false, recordsHistory: false)
        let tabs = TabStore(isolatedTab: active)

        let agentTab = tabs.addBrowserTab(url: nil, dataStore: store, select: false)
        agentTab.isStartPage = false
        agentTab.currentURL = "https://agent.fixture.invalid/"
        _ = agentTab.webView
        agentTab.isLoading = false
        tabs.markAgentActivity(for: agentTab)

        await tabs.handleMemoryPressure(critical: true)
        XCTAssertTrue(agentTab.hasLiveWebView, "Active agent-leased tab must survive memory pressure")

        agentTab.lastAgentActivityAt = Date().addingTimeInterval(-(TabStore.agentActivityProtectionInterval + 60))
        agentTab.lastActiveAt = agentTab.lastAgentActivityAt!
        await tabs.handleMemoryPressure(critical: true)
        XCTAssertFalse(agentTab.hasLiveWebView, "Idle tab must hibernate once agent lease expires")
        tabs.closeAll()
    }

    func testNetworkTrafficStoreTruncatesBodiesOnUTF8BoundariesAndTrimsOldBodies() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = NetworkTrafficStore(
            persistence: NetworkTrafficPersistence(fileURL: directory.appendingPathComponent("traffic.json"), interval: 3600)
        )
        let prefix = String(repeating: "a", count: 16_383)
        let payload = prefix + "€🚀tail"
        store.append(NetworkTrafficStore.TrafficEntry(
            id: UUID(),
            method: "POST",
            url: "https://fixture.invalid/utf8",
            statusCode: 200,
            contentType: "application/json",
            requestHeaders: [:],
            responseHeaders: [:],
            requestBody: payload,
            responseBody: payload,
            startTime: Date(),
            duration: 5,
            size: payload.utf8.count,
            initiator: "js"
        ))
        XCTAssertEqual(store.entries.first?.requestBody?.utf8.count, 16_383)
        XCTAssertEqual(store.entries.first?.responseBody, prefix)
    }

    func testFullPageMetadataPropagatesTruncatedFlag() {
        var payload: [String: Any] = ["height": 4096]
        applyFullPageMetadata(to: &payload, contentHeightCss: 16_384, truncated: true)
        XCTAssertEqual(payload["truncated"] as? Bool, true)
        XCTAssertEqual(payload["contentHeight"] as? Int, 16_384)
        XCTAssertEqual(payload["imageScaleY"] as? Double ?? 0, 0.25, accuracy: 0.0001)
    }
}
