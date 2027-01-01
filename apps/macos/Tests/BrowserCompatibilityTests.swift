import WebKit
import XCTest
@testable import KelpieBrowser

@MainActor private enum CaptureBrowser {
    static var view: WKWebView?
}

@MainActor
final class BrowserCompatibilityTests: XCTestCase {
    private static func capture(_ agent: String) -> [String: Any] {
        [
            "success": true, "cached": false,
            "profile": ["capturedAt": 1, "headers": ["user-agent": agent, "accept-language": "en"]],
            "overrides": ["userAgent": agent, "acceptLanguage": "en"]
        ]
    }

    func testWebKitVisitsBothLoopbackPagesAndReusesTheCapture() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let path = directory.appendingPathComponent("compatibility.json").path
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.customUserAgent = "WebKitCapture/1.0"
        CaptureBrowser.view = view
        defer {
            CaptureBrowser.view = nil
            try? FileManager.default.removeItem(at: directory)
        }
        let captured = await BrowserIdentityCapture.read(path: path, refresh: false) { pointer in
            guard let pointer, let url = URL(string: String(cString: pointer)), url.host == "127.0.0.1" else { return 0 }
            DispatchQueue.main.async { CaptureBrowser.view?.load(URLRequest(url: url)) }
            return 1
        }
        let first = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(captured)) as? [String: Any])
        XCTAssertEqual(first["cached"] as? Bool, false)
        XCTAssertEqual(BrowserIdentity(first)?.userAgent, view.customUserAgent)
        let reused = await BrowserIdentityCapture.read(path: path, refresh: false) { _ in 0 }
        let cached = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(reused)) as? [String: Any])
        XCTAssertEqual(cached["cached"] as? Bool, true)
        XCTAssertEqual(BrowserIdentity(cached)?.userAgent, view.customUserAgent)
    }

    func testCaptureAndRefreshKeepOneTargetAndRestoreExistingOverride() async throws {
        let router = Router()
        let context = HandlerContext()
        router.handlerContext = context
        let tabId: String
        let view: WKWebView
        #if os(macOS)
        let tab = Tab(spec: TabSpec(persistent: false, dataStore: .nonPersistent()))
        let store = TabStore(isolatedTab: tab)
        let windowId = UUID().uuidString
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 320), styleMask: [.titled], backing: .buffered, defer: false)
        view = tab.renderer.webView
        window.contentView = view
        WindowRegistry.shared.register(id: windowId, window: window, tabStore: store)
        context.targetsRegisteredTabs = true
        defer {
            WindowRegistry.shared.unregister(id: windowId)
            tab.renderer.invalidate()
        }
        #else
        view = WKWebView()
        let tab = BrowserTab(webView: view, recordsHistory: false)
        context.tabStore = TabStore(isolatedTab: tab)
        context.webView = view
        #endif
        tabId = tab.id.uuidString
        view.customUserAgent = "Prior/1"
        let other = WKWebView()
        let before = other.customUserAgent
        var captures = 0
        CompatibilityHandler(context: context) { _ in
            captures += 1
            if captures == 3 { return errorResponse(code: "TIMEOUT", message: "No browser response") }
            return Self.capture("Browser/\(captures)")
        }.register(on: router)
        let status = await router.handle(method: "get-compatibility-mode", body: ["tabId": tabId])
        XCTAssertEqual(status.json["enabled"] as? Bool, false)
        let invalid = await router.handle(method: "set-compatibility-mode", body: ["tabId": tabId, "enabled": 1])
        XCTAssertEqual(invalid.json["success"] as? Bool, false)
        XCTAssertEqual(captures, 0)
        let enabled = await router.handle(method: "set-compatibility-mode", body: ["tabId": tabId, "enabled": true])
        XCTAssertEqual(enabled.json["applied"] as? [String], ["userAgent"])
        XCTAssertEqual(view.customUserAgent, "Browser/1")
        let refreshed = await router.handle(method: "refresh-compatibility-mode", body: ["tabId": tabId])
        XCTAssertEqual(refreshed.json["enabled"] as? Bool, true)
        XCTAssertEqual(view.customUserAgent, "Browser/2")
        let failed = await router.handle(method: "refresh-compatibility-mode", body: ["tabId": tabId])
        XCTAssertEqual(failed.json["success"] as? Bool, false)
        XCTAssertEqual(view.customUserAgent, "Browser/2")
        let profile = await router.handle(method: "refresh-compatibility-mode", body: [:])
        XCTAssertNil(profile.json["tabId"])
        XCTAssertNil(profile.json["overrides"])
        XCTAssertEqual(view.customUserAgent, "Browser/2")
        let disabled = await router.handle(method: "set-compatibility-mode", body: ["tabId": tabId, "enabled": false])
        XCTAssertEqual(disabled.json["enabled"] as? Bool, false)
        XCTAssertEqual(view.customUserAgent, "Prior/1")
        XCTAssertEqual(other.customUserAgent, before)
        XCTAssertEqual(captures, 4)
    }

    func testIdentityIsAppliedBeforeLoadingAReplacementWebView() async throws {
        let state = TabCompatibility()
        state.apply(try XCTUnwrap(BrowserIdentity(Self.capture("Browser/8"))), to: WKWebView())
        let replacement = WKWebView()
        replacement.customUserAgent = "Baseline/4"
        state.restore(on: replacement)
        replacement.loadHTMLString("<title>Local test</title>", baseURL: nil)
        let deadline = Date().addingTimeInterval(5)
        while replacement.isLoading && Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        let value = try await replacement.evaluateJavaScript("navigator.userAgent") as? String
        XCTAssertEqual(value, "Browser/8")
        state.apply(nil, to: replacement)
        XCTAssertEqual(replacement.customUserAgent, "Baseline/4")
    }
}
