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

        let bg1 = tabs.addBrowserTab(url: "https://one.fixture.invalid/", dataStore: store, select: false)
        let bg2 = tabs.addBrowserTab(url: "https://two.fixture.invalid/", dataStore: store, select: false)
        let bg3 = tabs.addBrowserTab(url: "https://three.fixture.invalid/", dataStore: store, select: false)
        XCTAssertTrue(bg1.hasLiveWebView)
        XCTAssertTrue(bg2.hasLiveWebView)
        XCTAssertTrue(bg3.hasLiveWebView)

        bg1.webView.stopLoading()
        bg2.webView.stopLoading()
        bg3.webView.stopLoading()
        bg1.isLoading = false
        bg2.isLoading = false
        bg3.isLoading = false
        bg1.lastActiveAt = Date().addingTimeInterval(-60)
        bg2.lastActiveAt = Date().addingTimeInterval(-45)
        bg3.lastActiveAt = Date().addingTimeInterval(-5)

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
