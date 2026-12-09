import WebKit
import XCTest
@testable import KelpieBrowser

final class BrowserUserAgentTests: XCTestCase {
    @MainActor
    func testBrowserAndAccountLoginIdentifyAsSystemSafari() async throws {
        let store = WKWebsiteDataStore.nonPersistent()
        let browser = WKWebViewRenderer(dataStore: store)
        let login = UOALoginWebController(dataStore: store)
        defer {
            login.stop()
            browser.invalidate()
        }

        XCTAssertNil(browser.webView.customUserAgent)
        XCTAssertNil(login.webView.customUserAgent)
        let safari = try XCTUnwrap(Bundle(path: "/Applications/Safari.app"))
        let version = try XCTUnwrap(safari.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
        let browserAgent = try await browser.webView.evaluateJavaScript("navigator.userAgent") as? String
        let loginAgent = try await login.webView.evaluateJavaScript("navigator.userAgent") as? String
        XCTAssertEqual(browserAgent, loginAgent)
        XCTAssertTrue(try XCTUnwrap(browserAgent).hasSuffix(" Version/\(version) Safari/605.1.15"))
    }

    func testInvalidUserAgentIsRejected() {
        XCTAssertTrue(BrowserUserAgent.isValid(""))
        XCTAssertTrue(BrowserUserAgent.isValid("Example/1.2 (integration test)"))
        XCTAssertFalse(BrowserUserAgent.isValid("Example/1.2\r\nInjected: true"))
        XCTAssertFalse(BrowserUserAgent.isValid(" Example/1.2"))
        XCTAssertFalse(BrowserUserAgent.isValid("Example/1.2 "))
        XCTAssertFalse(BrowserUserAgent.isValid("Example/1.2 ☃"))
    }
}
