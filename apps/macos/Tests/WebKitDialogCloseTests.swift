import XCTest
@testable import KelpieBrowser

@MainActor
final class WebKitDialogCloseTests: XCTestCase {
    func testClosingTabsDismissesOnlyTheirOwnPendingDialogOnce() {
        let first = Tab()
        let store = TabStore(isolatedTab: first)
        defer { store.closeAll() }
        let second = store.addTab()
        var firstReplies: [String?] = []
        var secondReplies: [String?] = []
        first.renderer.dialogState.enqueue(.init(type: .prompt, message: "Name?", defaultText: "Guest") {
            firstReplies.append($0)
        })
        second.renderer.dialogState.enqueue(.init(type: .confirm, message: "Continue?", defaultText: nil) {
            secondReplies.append($0)
        })

        store.closeTab(id: second.id)
        XCTAssertEqual(secondReplies, [nil])
        XCTAssertNil(second.renderer.webView.uiDelegate)
        XCTAssertTrue(firstReplies.isEmpty)
        XCTAssertNotNil(first.renderer.dialogState.current)

        store.closeTab(id: first.id)
        XCTAssertEqual(firstReplies, [nil])
        XCTAssertNil(first.renderer.dialogState.current)
        first.renderer.invalidate()
        XCTAssertEqual(firstReplies.count, 1)
    }
}
