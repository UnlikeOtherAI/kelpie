import AppKit
import XCTest
@testable import KelpieBrowser

@MainActor
final class CEFHostViewLayoutTests: XCTestCase {
    #if !KELPIE_WEBKIT_ONLY
    func testRepeatedLayoutWithUnchangedBoundsDoesNotLoop() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 1000, height: 700))
        window.contentView = container

        let host = CEFHostView(frame: container.bounds)
        let child = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        let grandchild = NSView(frame: NSRect(x: 0, y: 44, width: 640, height: 436))
        child.addSubview(grandchild)
        host.addSubview(child)

        var attachCount = 0
        var geometryChangeCount = 0
        host.onBoundsReady = { attachCount += 1 }
        host.onGeometryDidChange = { _ in geometryChangeCount += 1 }

        container.addSubview(host)
        XCTAssertEqual(attachCount, 1)
        XCTAssertEqual(geometryChangeCount, 0)
        XCTAssertEqual(child.frame, host.bounds)
        XCTAssertEqual(grandchild.frame, child.bounds)

        // Repeated layout passes at the same geometry must be no-ops and never re-enter.
        for _ in 0..<10 {
            host.needsLayout = true
            host.layoutSubtreeIfNeeded()
        }
        XCTAssertEqual(attachCount, 1)
        XCTAssertEqual(geometryChangeCount, 0)

        // A real bounds resize notifies exactly once and keeps child/grandchild aligned.
        host.frame = NSRect(x: 0, y: 0, width: 1200, height: 800)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(geometryChangeCount, 1)
        XCTAssertEqual(child.frame, host.bounds)
        XCTAssertEqual(grandchild.frame, child.bounds)

        // Shifting origin inside the window without changing size notifies once so
        // Chromium updates its window/screen coordinate mapping.
        host.frame = NSRect(x: 0, y: 44, width: 1200, height: 800)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(geometryChangeCount, 2)
    }
    #endif
}
