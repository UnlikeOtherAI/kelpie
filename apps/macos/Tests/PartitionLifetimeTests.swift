import WebKit
import XCTest
@testable import KelpieBrowser

@MainActor
final class PartitionLifetimeTests: XCTestCase {
    private let partitionID = "session-\(UUID().uuidString)"
    private let handler = BrowserManagementHandler(context: HandlerContext(), viewportState: ViewportState())

    private func spec(_ body: [String: Any]) throws -> TabSpec {
        guard case .resolved(let result) = handler.tabSpec(from: body) else {
            throw CocoaError(.coderInvalidValue)
        }
        return result
    }

    private func register(_ store: TabStore) -> String {
        let id = UUID().uuidString
        WindowRegistry.shared.register(id: id, window: nil, tabStore: store)
        return id
    }

    func testOrdinaryTabsStaySharedAfterClose() throws {
        let first = Tab(spec: try spec([:]))
        let store = TabStore(isolatedTab: first)
        defer { store.closeAll() }
        let next = store.addTab(spec: try spec(["name": "Label"]))
        store.closeTab(id: first.id)
        XCTAssertTrue(next.persistent)
        XCTAssertNil(next.partition)
        XCTAssertTrue(next.renderer.webView.configuration.websiteDataStore === KelpieWebsiteData.store)
    }

    func testTemporarySessionLivesUntilFinalTabAcrossWindows() async throws {
        let first = try spec(["partition": partitionID])
        XCTAssertFalse(first.persistent)
        let data = try XCTUnwrap(first.dataStore)
        XCTAssertFalse(data.isPersistent)
        let one = TabStore(isolatedTab: Tab(spec: first))
        let two = TabStore(isolatedTab: Tab(spec: try spec(["partition": partitionID, "persistent": false])))
        let ids = [register(one), register(two)]
        defer {
            one.closeAll()
            two.closeAll()
            for id in ids { WindowRegistry.shared.unregister(id: id) }
        }
        let cookie = try XCTUnwrap(HTTPCookie(properties: [
            .name: "fixture", .value: "yes", .domain: "test.invalid", .path: "/"
        ]))
        await data.httpCookieStore.setCookie(cookie)
        let trust = CertificateTrustStore.shared
        trust.allow(partition: partitionID, host: "test.invalid", port: 443, fingerprint: "ABC")
        one.closeAll()
        let live = try XCTUnwrap(PartitionRegistry.shared.rebind(id: partitionID))
        XCTAssertTrue(live.dataStore === data)
        let cookies = await live.dataStore.httpCookieStore.allCookies()
        XCTAssertEqual(cookies.map(\.name), ["fixture"])
        XCTAssertTrue(trust.isAllowed(partition: partitionID, host: "test.invalid", port: 443, fingerprint: "ABC"))

        two.closeTab(id: try XCTUnwrap(two.activeTabID))
        XCTAssertNil(two.activeTab?.partition)
        XCTAssertNil(PartitionRegistry.shared.rebind(id: partitionID))
        XCTAssertFalse(trust.isAllowed(partition: partitionID, host: "test.invalid", port: 443, fingerprint: "ABC"))
        let fresh = two.addTab(spec: try spec(["partition": partitionID]))
        let reopened = fresh.renderer.webView.configuration.websiteDataStore
        XCTAssertFalse(reopened === data)
        let after = await reopened.httpCookieStore.allCookies()
        XCTAssertTrue(after.isEmpty)
        two.closeTab(id: fresh.id)
        XCTAssertNil(PartitionRegistry.shared.rebind(id: partitionID))
    }

    func testSavedProfileSurvivesCloseAndRefusesTemporaryReuse() async throws {
        let store = TabStore(isolatedTab: Tab(spec: try spec(["partition": partitionID, "persistent": true])))
        store.closeAll()
        XCTAssertEqual(PartitionRegistry.shared.rebind(id: partitionID)?.persistent, true)
        XCTAssertTrue(try spec(["partition": partitionID]).persistent)
        XCTAssertThrowsError(try spec(["partition": partitionID, "persistent": false]))
        let result = await handler.deletePartition(["id": partitionID])
        XCTAssertEqual(result["success"] as? Bool, true)
    }

    #if !KELPIE_WEBKIT_ONLY
    func testFailedEngineStartupKeepsTheOriginalSession() async {
        let state = RendererState()
        let original = state.activeEngine
        let target: RendererState.Engine = original == .webkit ? .chromium : .webkit
        let router = Router()
        RendererHandler(context: HandlerContext(), rendererState: state, onSwitch: { _ in })
            .register(on: router)
        let result = await router.handle(method: "set-renderer", body: ["engine": target.rawValue]).json
        XCTAssertEqual(result["success"] as? Bool, false)
        XCTAssertEqual(state.activeEngine, original)
    }
    #endif

    func testInvalidRequestDoesNotCreateStorage() async {
        XCTAssertThrowsError(try spec(["partition": 1]))
        for invalid in ["true", 1, NSNull()] as [Any] {
            XCTAssertThrowsError(try spec(["partition": partitionID, "persistent": invalid]))
        }
        let result = await handler.newTab(["partition": partitionID, "windowId": UUID().uuidString])
        XCTAssertEqual(result["success"] as? Bool, false)
        XCTAssertNil(PartitionRegistry.shared.rebind(id: partitionID))
    }
}
