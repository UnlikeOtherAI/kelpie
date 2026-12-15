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
    func testAddressBarCompletesPreviouslyVisitedAddress() {
        continueAfterFailure = false
        let app = XCUIApplication()
        let url = "https://www.example.com/"
        let history = """
        [{"id":"58D3B7CA-5774-4306-B8D4-5B178F082B17","url":"\(url)",
          "title":"Example Domain","timestamp":"2026-01-01T00:00:00Z"}]
        """
        app.launchArguments = [
            "-hideWelcomeCard", "YES", "-sessionTabsV2", "<>", "-sessionTabURLs", "()",
            "-homeURL", "about:blank", "-kelpie_history", history
        ]
        app.launch()
        let field = app.textFields["browser.url.field"]
        XCTAssertTrue(field.waitForExistence(timeout: 15))
        field.tap()
        field.typeText("examp\n")
        expectation(for: NSPredicate(format: "value == %@", url), evaluatedWith: field)
        waitForExpectations(timeout: 20)
    }
}
