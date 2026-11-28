import AppKit

final class TabBarContainerView: NSView {
    static let buttonWidth: CGFloat = 38
    let scrollView = TabStripScrollView()
    let scrollContent = TabStripDocumentView()
    let addButton = NSButton()

    var onFrameChange: ((CGRect) -> Void)?

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true

        // Scroll view — no vertical scroller, clipping
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.drawsBackground = false
        scrollView.wantsLayer = true
        addSubview(scrollView)

        scrollContent.wantsLayer = true
        scrollView.documentView = scrollContent

        // Add button (+)
        addButton.isBordered = false
        addButton.setButtonType(.momentaryPushIn)
        addButton.imagePosition = .imageOnly
        addButton.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "New Tab")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 18, weight: .regular))
        addButton.contentTintColor = NSColor.secondaryLabelColor
        addButton.wantsLayer = true
        addButton.layer?.cornerRadius = 5
        addButton.setAccessibilityIdentifier("browser.tabs.add")
        addSubview(addButton)
    }

    override func layout() {
        super.layout()
        onFrameChange?(frame)
    }

    override var mouseDownCanMoveWindow: Bool { true }

    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Not implemented") }
}

/// Mask the viewport itself so the fade follows scrolling without intercepting clicks.
final class TabStripScrollView: NSScrollView {
    private let fade = CAGradientLayer()

    override func reflectScrolledClipView(_ clipView: NSClipView) {
        super.reflectScrolledClipView(clipView)
        updateOverflowFade()
    }

    func updateOverflowFade() {
        guard let layer, let documentView, bounds.width > 0,
              documentView.bounds.maxX - documentVisibleRect.maxX > 0.5 else {
            layer?.mask = nil
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fade.frame = bounds
        fade.startPoint = CGPoint(x: 0, y: 0.5)
        fade.endPoint = CGPoint(x: 1, y: 0.5)
        fade.colors = [NSColor.black.cgColor, NSColor.black.cgColor, NSColor.clear.cgColor]
        fade.locations = [0, NSNumber(value: Double(max(0, 1 - 32 / bounds.width))), 1]
        layer.mask = fade
        CATransaction.commit()
    }
}
