import AppKit
import XCTest
@testable import KelpieBrowser

@MainActor
final class TabBarOverflowTests: XCTestCase {
    func testOverflowFadeFollowsScrollAndLeavesTabsClickable() {
        let first = Tab()
        let store = TabStore(isolatedTab: first)
        for _ in 0..<6 { store.addTab() }
        let container = TabBarContainerView(frame: NSRect(x: 0, y: 0, width: 400, height: BrowserChromeLayout.tabStripHeight))
        let parent = NSView(frame: container.frame)
        parent.addSubview(container)
        func hit(_ point: NSPoint) -> NSView? {
            container.hitTest(container.convert(point, to: parent))
        }
        let coordinator = TabBarCoordinator(onNewTab: {}, onCloseTab: { _ in }, onSelectTab: { _ in })
        coordinator.update(in: container, tabStore: store)

        let scroll = container.scrollView
        XCTAssertEqual(scroll.frame.minY, 10)
        XCTAssertEqual(scroll.frame.maxY, 32)
        XCTAssertEqual(container.addButton.frame.minY, scroll.frame.minY)
        XCTAssertEqual(container.addButton.frame.maxY, scroll.frame.maxY)
        XCTAssertFalse(scroll.hasHorizontalScroller)
        XCTAssertGreaterThan(scroll.documentVisibleRect.minX, 0)
        XCTAssertNil(scroll.layer?.mask)
        store.selectTab(id: first.id)
        coordinator.update(in: container, tabStore: store)
        XCTAssertEqual(scroll.documentVisibleRect.minX, 0, accuracy: 0.5)
        XCTAssertNotNil(scroll.layer?.mask)

        scroll.contentView.scroll(to: NSPoint(x: 110, y: 0))
        coordinator.update(in: container, tabStore: store)
        XCTAssertEqual(scroll.documentVisibleRect.minX, 110, accuracy: 0.5)
        let rowY = scroll.frame.midY
        XCTAssertTrue(hit(NSPoint(x: 130, y: rowY)) is TabPillView)
        XCTAssertTrue(hit(NSPoint(x: container.addButton.frame.midX, y: rowY)) === container.addButton)
        XCTAssertTrue(hit(NSPoint(x: 130, y: 8)) === container)

        container.setFrameSize(NSSize(width: 1100, height: BrowserChromeLayout.tabStripHeight))
        coordinator.relayout(in: container, tabStore: store)
        XCTAssertNil(scroll.layer?.mask)
        XCTAssertFalse(scroll.hasHorizontalScroller)
    }
}
