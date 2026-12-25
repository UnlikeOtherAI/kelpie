#if !KELPIE_WEBKIT_ONLY
import AppKit

/// Host `NSView` owning a single tab's embedded CEF browser hierarchy.
/// Synchronizes CEF child view frames directly on bounds changes without
/// triggering recursive `layoutSubtreeIfNeeded` feedback loops.
@MainActor
final class CEFHostView: NSView {
    var onBoundsReady: (() -> Void)?
    var onGeometryDidChange: ((NSSize) -> Void)?
    var onBecomeVisible: (() -> Void)?
    var onBecomeHidden: (() -> Void)?

    private var hasNotifiedAttach = false
    private var lastNotifiedWindowRect: NSRect = .zero
    private var lastBackingScaleFactor: CGFloat = 0
    private var isSyncingSubviews = false

    override var isHidden: Bool {
        didSet {
            guard isHidden != oldValue else { return }
            if isHidden { onBecomeHidden?() } else { onBecomeVisible?() }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            hasNotifiedAttach = false
            lastNotifiedWindowRect = .zero
            lastBackingScaleFactor = 0
            return
        }
        syncSubviewsToBounds()
        notifyGeometryIfNeeded()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        syncSubviewsToBounds()
        notifyGeometryIfNeeded()
    }

    override func layout() {
        super.layout()
        syncSubviewsToBounds()
        notifyGeometryIfNeeded()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        guard hasNotifiedAttach, let window, !bounds.isEmpty else { return }
        let scale = window.backingScaleFactor
        guard abs(scale - lastBackingScaleFactor) >= 0.01 else { return }
        lastBackingScaleFactor = scale
        onGeometryDidChange?(bounds.size)
    }

    /// Aligns CEF's immediate and nested web-contents views with `bounds`.
    /// Returns `true` if any child frame actually changed.
    @discardableResult
    func syncSubviewsToBounds() -> Bool {
        guard !isSyncingSubviews else { return false }
        let target = bounds
        guard target.width > 0, target.height > 0 else { return false }
        isSyncingSubviews = true
        defer { isSyncingSubviews = false }

        var changed = false
        for subview in subviews {
            if subview.autoresizingMask != [.width, .height] {
                subview.autoresizingMask = [.width, .height]
            }
            if subview.frame != target {
                subview.frame = target
                changed = true
            }
            let subBounds = subview.bounds
            for grandchild in subview.subviews {
                if grandchild.autoresizingMask != [.width, .height] {
                    grandchild.autoresizingMask = [.width, .height]
                }
                if grandchild.frame != subBounds {
                    grandchild.frame = subBounds
                    changed = true
                }
            }
        }
        return changed
    }

    private func notifyGeometryIfNeeded() {
        guard !isSyncingSubviews, window != nil else { return }
        guard bounds.width > 0, bounds.height > 0 else { return }
        let windowRect = convert(bounds, to: nil)
        if !hasNotifiedAttach {
            hasNotifiedAttach = true
            lastNotifiedWindowRect = windowRect
            lastBackingScaleFactor = window?.backingScaleFactor ?? 0
            onBoundsReady?()
            return
        }
        if !rectsApproximatelyEqual(windowRect, lastNotifiedWindowRect) {
            lastNotifiedWindowRect = windowRect
            onGeometryDidChange?(bounds.size)
        }
    }

    private func rectsApproximatelyEqual(_ lhs: NSRect, _ rhs: NSRect) -> Bool {
        abs(lhs.origin.x - rhs.origin.x) < 0.5 &&
            abs(lhs.origin.y - rhs.origin.y) < 0.5 &&
            abs(lhs.size.width - rhs.size.width) < 0.5 &&
            abs(lhs.size.height - rhs.size.height) < 0.5
    }
}
#endif
