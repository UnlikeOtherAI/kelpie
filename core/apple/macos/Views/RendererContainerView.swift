#if !KELPIE_WEBKIT_ONLY
@_implementationOnly import KelpieChromium
#endif
import SwiftUI
import WebKit

/// Non-interactive host placed behind the active renderer inside
/// `RendererContainerView`. Keeps actively agent-targeted background
/// `WKWebView`s attached to the live window (`isHidden == false`) so macOS
/// WebKit maintains a live rendering update pipeline and foreground WebContent
/// QoS without stealing focus, intercepting input, or drawing over the active
/// tab.
final class BackgroundWebKitHostView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        autoresizingMask = [.width, .height]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var acceptsFirstResponder: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }
    override func accessibilityChildren() -> [Any]? { [] }
}

/// Opaque, non-interactive backing placed immediately above
/// `BackgroundWebKitHostView` and below the active renderer whenever background
/// WebKit tabs are hosted, preventing visual bleed-through during loads or
/// transparent pages while keeping background WebViews unoccluded to WebKit.
final class BackgroundCoverView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        autoresizingMask = [.width, .height]
        updateLayer()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
    }
    override var acceptsFirstResponder: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }
    override func accessibilityChildren() -> [Any]? { [] }
}

/// Wraps the active renderer's NSView in SwiftUI.
struct RendererContainerView: NSViewRepresentable {
    let chromeAppearance: BrowserChromeAppearance
    @ObservedObject var rendererState: RendererState
    @ObservedObject var tabStore: TabStore
    var chromeUnderlap: CGFloat = 0
    var onHoverURL: (String) -> Void = { _ in }
    var onChromeScroll: (Bool) -> Void = { _ in }

    private var displayedRenderer: (any RendererEngine)? {
        tabStore.activeRenderer
    }

    @MainActor
    final class Coordinator {
        weak var attachedRenderer: (any RendererEngine)?
        private var eventMonitor: Any?
        private var scrollMonitor: Any?
        let hoverTracker = RendererHoverTracker()
        let chromeSampler = BrowserChromeSampler()
        var chromeUnderlap: CGFloat = 0
        var onChromeScroll: (Bool) -> Void = { _ in }

        /// Installs a local event monitor that resigns the WebView as first responder
        /// whenever the user clicks outside the renderer container. This allows SwiftUI
        /// controls elsewhere in the window (AI panel, resize separator, overlays) to
        /// receive mouse events normally.
        func installEventMonitor(for container: NSView) {
            guard eventMonitor == nil else { return }
            scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self, weak container] event in
                guard let container, let window = container.window, event.window === window,
                      window.attachedSheet == nil,
                      container.visibleRect.contains(container.convert(event.locationInWindow, from: nil)),
                      container.bounds.height - container.convert(event.locationInWindow, from: nil).y >= (self?.chromeUnderlap ?? 0),
                      let collapsed = BrowserChromeScroll.collapsed(deltaX: event.scrollingDeltaX, deltaY: event.scrollingDeltaY)
                else { return event }
                self?.hoverTracker.clear()
                self?.chromeSampler.sampleAfterScroll()
                // Ignore inertial momentum/rubber-band events so elastic bounce at page
                // boundaries cannot snap the toolbar in and out.
                guard event.momentumPhase.isEmpty else { return event }
                self?.onChromeScroll(collapsed)
                return event
            }
            eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak container] event in
                guard let container, let window = container.window, event.window === window else {
                    return event
                }
                let locationInContainer = container.convert(event.locationInWindow, from: nil)
                if !container.bounds.contains(locationInContainer) {
                    if let fr = window.firstResponder {
                        let cls = NSStringFromClass(type(of: fr))
                        if cls.contains("WKWeb") || cls.contains("CrWeb") || cls.contains("CEF") {
                            window.makeFirstResponder(nil)
                        }
                    }
                }
                return event
            }
        }

        deinit {
            if let monitor = eventMonitor { NSEvent.removeMonitor(monitor) }
            if let monitor = scrollMonitor { NSEvent.removeMonitor(monitor) }
        }
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.attachedRenderer?.willDeactivate()
        coordinator.hoverTracker.detach()
        coordinator.chromeSampler.update(webView: nil, onSample: { _ in })
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        context.coordinator.onChromeScroll = onChromeScroll
        context.coordinator.chromeUnderlap = chromeUnderlap
        let container = NSView()
        container.wantsLayer = true
        tabStore.rendererContainer = container
        attachActiveRenderer(to: container, coordinator: context.coordinator)
        context.coordinator.installEventMonitor(for: container)
        updateHover(in: container, coordinator: context.coordinator)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        context.coordinator.onChromeScroll = onChromeScroll
        context.coordinator.chromeUnderlap = chromeUnderlap
        tabStore.rendererContainer = container
        attachActiveRenderer(to: container, coordinator: context.coordinator)
        updateHover(in: container, coordinator: context.coordinator)
        removeClosedTabViews(from: container)
    }

    private func updateHover(in container: NSView, coordinator: Coordinator) {
        let webView = tabStore.activeEngine == .webkit &&
            tabStore.activeTab?.isStartPage != true &&
            tabStore.activeTab?.certificateWarning == nil
            ? displayedRenderer?.makeView() as? WKWebView : nil
        coordinator.chromeSampler.update(webView: webView, onSample: chromeAppearance.setSample)
        coordinator.hoverTracker.update(
            container: container,
            renderer: displayedRenderer,
            topInset: chromeUnderlap,
            onChange: onHoverURL
        )
    }

    /// Removes subviews that belong to closed or hibernated WebKit tabs.
    /// CEF views are retired asynchronously by `CEFRenderer.retire()`.
    private func removeClosedTabViews(from container: NSView) {
        let activeViews = Set(tabStore.tabs.compactMap { $0.webkitRenderer.map { ObjectIdentifier($0.makeView()) } })
        for subview in container.subviews {
            if let bgHost = subview as? BackgroundWebKitHostView {
                for hosted in bgHost.subviews where !activeViews.contains(ObjectIdentifier(hosted)) {
                    hosted.removeFromSuperview()
                }
                continue
            }
            if subview is BackgroundCoverView { continue }
            let isCEF = NSStringFromClass(type(of: subview)).contains("CEF")
            guard !isCEF else { continue }
            if !activeViews.contains(ObjectIdentifier(subview)) {
                subview.removeFromSuperview()
            }
        }
    }

    private func attachActiveRenderer(to container: NSView, coordinator: Coordinator) {
        let renderer = displayedRenderer
        let selectionChanged = renderer !== coordinator.attachedRenderer
        if selectionChanged { coordinator.attachedRenderer?.willDeactivate() }
        guard let renderer else {
            for subview in container.subviews where !(subview is BackgroundWebKitHostView) && !(subview is BackgroundCoverView) {
                subview.isHidden = true
            }
            tabStore.syncAgentBackgroundHosting()
            coordinator.attachedRenderer = nil
            return
        }
        if let wk = renderer as? WKWebViewRenderer {
            wk.isBackgroundHosted = false
            let leased = tabStore.activeTab.map { tabStore.hasActiveAgentLease($0) } ?? false
            wk.applyAgentActivityPolicy(backgroundHosted: false, agentLeased: leased)
        }
        let activeView = renderer.makeView()

        if #available(macOS 26.0, *) {
            for tab in tabStore.tabs {
                (tab.webkitRenderer?.makeView() as? WKWebView)?.obscuredContentInsets = NSEdgeInsets(
                    top: tab.id == tabStore.activeTabID && tab.engine == .webkit ? chromeUnderlap : 0,
                    left: 0,
                    bottom: 0,
                    right: 0
                )
            }
        }
        if activeView.frame != container.bounds {
            activeView.frame = container.bounds
        }
        if activeView.autoresizingMask != [.width, .height] {
            activeView.autoresizingMask = [.width, .height]
        }

        // Add the view if it isn't already a subview.
        // Keep dormant CEF views in their original container. Tab retirement
        // removes their CEF-owned child before removing the Swift host view.
        if activeView.superview !== container {
            container.addSubview(activeView)
        }

        #if !KELPIE_WEBKIT_ONLY
        for tab in tabStore.tabs where tab.id != tabStore.activeTabID && tab.engine == .chromium {
            tab.chromiumRenderer?.attachInBackground(to: container)
        }
        #endif

        tabStore.syncAgentBackgroundHosting()

        // Ensure the active renderer always stacks above the background cover.
        if let cover = container.subviews.first(where: { $0 is BackgroundCoverView }),
           let coverIdx = container.subviews.firstIndex(of: cover),
           let activeIdx = container.subviews.firstIndex(of: activeView),
           activeIdx < coverIdx {
            container.addSubview(activeView, positioned: .above, relativeTo: cover)
        }

        // Show the active view, hide all other foreground-slot subviews.
        let hidesRenderer = tabStore.activeTab?.isStartPage == true || tabStore.activeTab?.certificateWarning != nil
        for subview in container.subviews where !(subview is BackgroundWebKitHostView) && !(subview is BackgroundCoverView) {
            subview.isHidden = subview !== activeView || hidesRenderer
        }

        renderer.didActivate()
        coordinator.attachedRenderer = renderer
    }
}
