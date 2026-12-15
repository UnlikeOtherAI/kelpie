import UIKit
import XCTest

/// Opens every panel the browser can present and keeps a screenshot of each, so the
/// layout of the whole app can be reviewed from one result bundle per device.
///
/// The page comes from `TEST_RUNNER_KELPIE_TOUR_URL` when set; otherwise a local
/// fixture that issues its own requests is used, so the tour needs no network.
final class ScreenTourUITests: XCTestCase {
    private var app: XCUIApplication!
    private var step = 0

    private var tourURL: String {
        if let custom = ProcessInfo.processInfo.environment["KELPIE_TOUR_URL"], !custom.isEmpty { return custom }
        let html = """
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <title>Screen tour fixture</title>
        <style>body{margin:0;font:20px system-ui;background:#f4f6fb;color:#142240}
        header{padding:28px}section{height:2400px;padding:28px}</style>
        <header>Screen tour fixture</header><section>Scroll this page</section>
        <script>
        fetch('data:application/json,{"tour":true}').then(r => r.text()).catch(() => {});
        fetch('data:text/plain,missing', {method: 'POST', body: 'name=kelpie'}).catch(() => {});
        </script>
        """
        return "data:text/html;base64," + Data(html.utf8).base64EncodedString()
    }

    @MainActor
    func testScreenTour() {
        continueAfterFailure = true
        let tablet = UIDevice.current.userInterfaceIdiom == .pad
        XCUIDevice.shared.orientation = tablet ? .landscapeLeft : .portrait
        XCUIDevice.shared.appearance = .light
        app = XCUIApplication()
        app.launchArguments = [
            "-hideWelcomeCard", "YES", "-sessionTabsV2", "<>", "-sessionTabURLs", "()", "-homeURL", tourURL
        ]
        app.launch()
        let field = app.textFields["browser.url.field"]
        XCTAssertTrue(field.waitForExistence(timeout: 20))
        XCTAssertTrue(app.webViews.firstMatch.waitForExistence(timeout: 20))
        sleep(4)
        capture("page")

        tourChrome(field: field)
        tourPanels()
        tourSettings()

        XCUIDevice.shared.appearance = .dark
        sleep(1)
        capture("dark-page")
        if openMore("Network inspector") { capture("dark-network"); done() }
        if openMore("Settings") { capture("dark-settings"); done() }
        if openMore("History") { capture("dark-history"); done() }
        XCUIDevice.shared.appearance = .light

        if !tablet {
            XCUIDevice.shared.orientation = .landscapeLeft
            sleep(2)
            capture("landscape-page")
            if openMore("Settings") { capture("landscape-settings"); done() }
            XCUIDevice.shared.orientation = .portrait
            sleep(1)
        }

        expandBar()
        app.buttons["browser.more"].tap()
        let add = app.buttons.matching(identifier: "browser.tabs.add").allElementsBoundByIndex.last
        if add?.waitForExistence(timeout: 5) == true {
            add?.tap()
            sleep(2)
            capture("start-page")
        }
    }

    @MainActor
    private func tourChrome(field: XCUIElement) {
        app.webViews.firstMatch.swipeUp()
        sleep(1)
        capture("bar-collapsed")
        expandBar()
        field.tap()
        if app.keyboards.firstMatch.waitForExistence(timeout: 5) { capture("address-editing") }
        let cancel = app.buttons["Cancel"]
        if cancel.waitForExistence(timeout: 3) { cancel.tap() }

        app.buttons["browser.more"].tap()
        sleep(1)
        capture("more-menu")
        let tabs = app.buttons["browser.tabs.count"]
        if tabs.waitForExistence(timeout: 5) {
            tabs.tap()
            XCTAssertTrue(app.otherElements["browser.tabs.overview"].waitForExistence(timeout: 5))
            capture("tabs-overview")
            done()
        }
        let fab = app.buttons["browser.menu.fab"]
        if fab.waitForExistence(timeout: 2), fab.isHittable {
            fab.tap()
            sleep(1)
            capture("floating-menu")
            fab.tap()
        }
    }

    @MainActor
    private func tourPanels() {
        if openMore("Bookmarks") {
            capture("bookmarks")
            let add = app.buttons["browser.bookmarks.add"]
            if add.waitForExistence(timeout: 3) {
                add.tap()
                sleep(1)
                capture("bookmarks-add")
                for label in ["Bookmark", "New Bookmark", "Add Bookmark", "Add Current Page"] where app.buttons[label].exists {
                    app.buttons[label].tap()
                    sleep(1)
                    capture("bookmarks-editor")
                    break
                }
                let cancel = app.buttons["Cancel"]
                if cancel.exists { cancel.tap() }
            }
            let close = app.buttons["browser.bookmarks.done"]
            if close.waitForExistence(timeout: 3) { close.tap() } else { done() }
        }
        if openMore("History") {
            XCTAssertTrue(app.navigationBars["History"].waitForExistence(timeout: 5))
            capture("history")
            done()
        }
        if openMore("Network inspector") {
            XCTAssertTrue(app.navigationBars["Network"].waitForExistence(timeout: 5))
            capture("network")
            let row = app.cells.firstMatch
            if row.waitForExistence(timeout: 3) {
                row.tap()
                sleep(1)
                capture("network-detail")
                app.swipeUp()
                capture("network-detail-lower")
                app.navigationBars.buttons.firstMatch.tap()
            }
            done()
        }
        if openMore("AI") {
            sleep(1)
            capture("ai")
            app.swipeUp()
            capture("ai-lower")
            done()
        }
        if openMore("Show welcome screen") {
            let start = app.buttons["Get Started"]
            if start.waitForExistence(timeout: 5) {
                capture("welcome")
                start.tap()
            }
        }
    }

    @MainActor
    private func tourSettings() {
        guard openMore("Settings") else { return }
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        capture("settings-1")
        for page in 2...5 {
            app.swipeUp()
            capture("settings-\(page)")
        }
        // Reopening Settings returns to its top. Swiping back up there instead can drag the whole
        // sheet away once the list reaches its start.
        done()
        guard openMore("Settings") else { return }
        let paired = app.buttons["Paired Clients"]
        for _ in 0..<4 where !paired.isHittable { app.swipeUp(velocity: .slow) }
        if paired.isHittable {
            paired.tap()
            sleep(1)
            capture("paired-clients")
            app.navigationBars.buttons.firstMatch.tap()
        }
        done()
    }

    /// Opens the More menu and picks one item; reports whether it was there.
    @MainActor
    private func openMore(_ label: String) -> Bool {
        expandBar()
        let more = app.buttons["browser.more"]
        guard more.waitForExistence(timeout: 5), more.isHittable else {
            capture("missing-more-before-\(label)")
            XCTFail("More menu unavailable before \(label)")
            return false
        }
        more.tap()
        // A tablet keeps some destinations in its toolbar too, under the open menu. The menu's own
        // item is the later match; a tap aimed at the toolbar one lands on whatever the menu shows there.
        let matches = app.buttons.matching(NSPredicate(format: "label == %@", label))
        _ = matches.firstMatch.waitForExistence(timeout: 5)
        let item = matches.element(boundBy: max(matches.count - 1, 0))
        guard item.waitForExistence(timeout: 2) else {
            capture("missing-\(label)")
            XCTFail("More menu has no \(label)")
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
            return false
        }
        item.tap()
        sleep(1)
        return true
    }

    @MainActor
    private func expandBar() {
        let collapsed = app.buttons["browser.bottom-bar.collapsed"]
        if collapsed.exists, collapsed.isHittable { collapsed.tap() }
    }

    /// Closes the presented panel through its own Done control.
    @MainActor
    private func done() {
        let button = app.buttons["Done"].firstMatch
        if button.waitForExistence(timeout: 3), button.isHittable {
            button.tap()
        } else {
            capture("missing-done")
            XCTFail("Presented panel has no reachable Done control")
            app.swipeDown(velocity: .fast)
        }
        sleep(1)
    }

    @MainActor
    private func capture(_ name: String) {
        step += 1
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "tablet" : "phone"
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = String(format: "ios-%@-%02d-%@", device, step, name)
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
