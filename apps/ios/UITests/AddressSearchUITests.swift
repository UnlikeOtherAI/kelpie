import XCTest

final class AddressSearchUITests: XCTestCase {
    @MainActor
    func testBareWordOpensGoogleSearch() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "-hideWelcomeCard", "YES", "-sessionTabsV2", "<>", "-sessionTabURLs", "()",
            "-homeURL", "about:blank", "-kelpie_history", "[]"
        ]
        app.launch()
        let field = app.textFields["browser.url.field"]
        XCTAssertTrue(field.waitForExistence(timeout: 15))
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        field.typeText("GitHub")
        XCTAssertEqual(field.value as? String, "GitHub", "The first tap selects the entire current address")
        field.typeText("\n")
        let navigated = NSPredicate(format: "value BEGINSWITH %@", "https://www.google.com/search?q=GitHub")
        expectation(for: navigated, evaluatedWith: field)
        waitForExpectations(timeout: 20)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "address-search-google"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    @MainActor
    func testAddressBarCompletesPreviouslyEnteredAddress() {
        continueAfterFailure = false
        let app = XCUIApplication()
        let url = "https://example.com/"
        app.launchArguments = [
            "-hideWelcomeCard", "YES", "-sessionTabsV2", "<>", "-sessionTabURLs", "()",
            "-homeURL", "about:blank", "-kelpie_history", "[]"
        ]
        app.launch()
        let field = app.textFields["browser.url.field"]
        XCTAssertTrue(field.waitForExistence(timeout: 15))
        field.tap()
        field.typeText(url + "\n")
        assertAddress(url, field)
        field.tap()
        field.typeText("about:blank\n")
        assertAddress("about:blank", field)
        field.tap()
        field.typeText("examp\n")
        assertAddress(url, field)
    }

    @MainActor
    private func assertAddress(_ url: String, _ field: XCUIElement, line: UInt = #line) {
        let arrived = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", url), object: field)
        if XCTWaiter.wait(for: [arrived], timeout: 20) != .completed {
            XCTAssertEqual(field.value as? String, url, line: line)
        }
    }
}
