import WebKit
import XCTest
@testable import KelpieBrowser

@MainActor
final class BrowserUserAgentTests: XCTestCase {
    func testBrowserAndAccountLoginUseWebKitDefaults() {
        let store = WKWebsiteDataStore.nonPersistent()
        let browser = WKWebViewRenderer(dataStore: store)
        let login = UOALoginWebController(dataStore: store)

        XCTAssertNil(browser.webView.customUserAgent)
        XCTAssertNil(login.webView.customUserAgent)
        login.stop()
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
