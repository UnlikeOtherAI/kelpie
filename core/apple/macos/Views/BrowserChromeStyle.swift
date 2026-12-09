import AppKit
import SwiftUI

/// One adaptive palette for the browser chrome; web content keeps its own appearance.
enum BrowserChromeStyle {
    static let surfaceColor = color(light: 0xffffff, dark: 0x24262c)
    static let tabsColor = ChromeRGB.tabGray.color
    static let inkColor = color(light: 0x26334d, dark: 0xe3e8f2)
    static let surface = Color(nsColor: surfaceColor)
    static let tabs = Color(nsColor: tabsColor)
    static let ink = Color(nsColor: inkColor)
    static let muted = Color(nsColor: color(light: 0x78859d, dark: 0x9ca8bf))
    static let address = Color(nsColor: color(light: 0xf1f3f8, dark: 0x30343d))
    static let separator = Color(nsColor: color(light: 0xdde3ed, dark: 0x414652))

    private static func color(light: UInt32, dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            let value = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(
                    srgbRed: CGFloat((value >> 16) & 255) / 255,
                    green: CGFloat((value >> 8
                ) & 255) / 255,
                           blue: CGFloat(value & 255) / 255,
                           alpha: 1)
        }
    }
}

/// Keep the native underlap and the visible rows in agreement when bookmarks change.
enum BrowserChromeLayout {
    // AppKit sets the height of a right-hand titlebar accessory. Keep the
    // content spacer at the native strip height and take drag space inside it.
    static let tabStripHeight: CGFloat = 32
    static let tabDragHeight: CGFloat = 10
    static let navigationHeight: CGFloat = 44
    static let favouritesHeight: CGFloat = 29

    static func underlap(collapsed: Bool, hasBookmarks: Bool) -> CGFloat {
        tabStripHeight + (collapsed ? 0 : navigationHeight + (hasBookmarks ? favouritesHeight : 0))
    }
}

struct PageShareButton: NSViewRepresentable {
    let url: URL?
    var tintColor: NSColor?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> ToolbarButtonView {
        let button = ToolbarButtonView(systemName: "square.and.arrow.up")
        button.setAccessibilityIdentifier("browser.action.share")
        button.setAccessibilityLabel("Share page")
        button.target = context.coordinator
        button.action = #selector(Coordinator.share(_:))
        return button
    }

    func updateNSView(_ button: ToolbarButtonView, context: Context) {
        context.coordinator.url = url
        button.isEnabled = url != nil
        button.chromeTintColor = tintColor
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ToolbarButtonView, context: Context) -> CGSize? {
        CGSize(width: 32, height: 34)
    }

    final class Coordinator: NSObject {
        var url: URL?
        @objc func share(_ sender: NSButton) {
            guard let url else { return }
            NSSharingServicePicker(items: [url]).show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
        }
    }
}
