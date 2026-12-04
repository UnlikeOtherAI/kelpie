import WebKit
import XCTest
@testable import KelpieBrowser

final class BrowserUserAgentTests: XCTestCase {
    @MainActor
    func testBrowserAndAccountLoginUseWebKitDefaults() async {
        let store = WKWebsiteDataStore.nonPersistent()
        let browser = WKWebViewRenderer(dataStore: store)
        let login = UOALoginWebController(dataStore: store)
        defer {
            login.stop()
            browser.invalidate()
        }

        XCTAssertNil(browser.webView.customUserAgent)
        XCTAssertNil(login.webView.customUserAgent)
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
