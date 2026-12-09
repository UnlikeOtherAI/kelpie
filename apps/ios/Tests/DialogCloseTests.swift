import WebKit
import XCTest
@testable import KelpieBrowser

@MainActor
final class DialogCloseTests: XCTestCase {
    func testClosingAnotherTabPreservesConfirmationUntilItsOwnerCloses() {
        let context = HandlerContext()
        let first = BrowserTab(webView: WKWebView(), recordsHistory: false)
        let tabs = TabStore(isolatedTab: first, handlerContext: context)
        let second = tabs.addBrowserTab(url: nil, dataStore: .nonPersistent())
        defer { tabs.closeAll() }
        var replies: [String?] = []
        context.dialogState.enqueue(.init(owner: ObjectIdentifier(first.webView), type: .confirm, message: "Continue?", defaultText: nil) {
            replies.append($0)
        })

        tabs.closeBrowserTab(id: second.id)
        XCTAssertTrue(replies.isEmpty)
        tabs.closeBrowserTab(id: first.id)
        XCTAssertEqual(replies, [nil])
        XCTAssertFalse(context.dialogState.handle(action: "accept").handled)
    }
}
