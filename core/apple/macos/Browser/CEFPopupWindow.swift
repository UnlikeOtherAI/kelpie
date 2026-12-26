#if !KELPIE_WEBKIT_ONLY
@_implementationOnly import KelpieChromium
import AppKit
import Combine

/// A secondary Chromium (CEF) browsing context tied to its opener, with the
/// actual origin in native window chrome and a tab ID for browser control.
@MainActor
final class CEFPopupWindow: NSObject, NSWindowDelegate, BrowserPopupWindow {
    let id = UUID()
    let popupBridge: CEFBridge
    var onClose: (() -> Void)?

    private let window: NSWindow
    private let tabStore: TabStore
    private weak var tabHost: TabStore?
    private weak var openerWindow: NSWindow?
    private var urlObservation: AnyCancellable?
    private var isClosed = false

    init(opener: Tab, targetURL: URL?, suggestedSize: CGSize, tabHost: TabStore) {
        let parent = opener.chromiumRenderer?.containerView.window
            ?? WindowRegistry.shared.entry(containingTabId: opener.id)?.window
        openerWindow = parent
        let screen = parent?.screen ?? NSScreen.main
        let available = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 900, height: 750)
        let requestedWidth = suggestedSize.width > 0 ? suggestedSize.width : 520
        let requestedHeight = suggestedSize.height > 0 ? suggestedSize.height : 680
        let width = min(max(requestedWidth, 360), available.width)
        let height = min(max(requestedHeight, 360), available.height - 36)
        let contentRect = NSRect(x: 0, y: 0, width: width, height: height)

        let containerView = CEFHostView(frame: contentRect)
        let spec = TabSpec(
            engine: .chromium,
            partition: opener.partition,
            persistent: opener.persistent,
            isPopup: true,
            openerTabID: opener.id,
            startAsPage: true
        )
        let tab = Tab(spec: spec, defaultEngine: .chromium)
        let bridge = CEFBridge(
            forPopupWithParentView: containerView,
            url: targetURL,
            identifier: tab.id.uuidString
        )
        let chromiumRenderer = CEFRenderer(
            tabID: tab.id,
            partition: opener.partition,
            popupBridge: bridge,
            containerView: containerView
        )
        tab.chromiumRenderer = chromiumRenderer
        if let targetURL {
            tab.currentURL = targetURL.absoluteString
        }

        popupBridge = bridge
        self.tabHost = tabHost
        let store = TabStore(isolatedTab: tab, tabHost: tabHost)
        tabStore = store

        window = NSWindow(
            contentRect: contentRect,
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false,
            screen: screen
        )
        super.init()

        window.title = "Pop-up"
        window.isReleasedWhenClosed = false
        window.setFrameOrigin(NSPoint(x: available.midX - width / 2, y: available.midY - window.frame.height / 2))
        window.contentView = containerView
        window.delegate = self

        wireRenderer(chromiumRenderer, tab: tab, store: store)
    }

    private func wireRenderer(_ chromiumRenderer: CEFRenderer, tab: Tab, store: TabStore) {
        chromiumRenderer.onStateChange = { [weak store, weak tab, weak chromiumRenderer] in
            guard let store, let tab, let chromiumRenderer else { return }
            store.rendererStateChanged(tab, from: chromiumRenderer)
        }
        chromiumRenderer.onOpenTab = { [weak store, weak tab] url in
            guard let store, let tab else { return }
            store.openChromiumTab(url, from: tab)
        }
        chromiumRenderer.onCreatePopup = { [weak store, weak tab] url, size in
            guard let store, let tab else { return nil }
            return store.openChromiumPopup(for: tab, targetURL: url, suggestedSize: size)
        }
        chromiumRenderer.onClose = { [weak self] in self?.close() }
        setWindowTitle(tab.currentURL)
        urlObservation = tab.$currentURL.sink { [weak self] url in
            self?.setWindowTitle(url)
        }
    }

    func show() {
        WindowRegistry.shared.register(id: id.uuidString, window: window, tabStore: tabStore, isPopupWindow: true)
        WindowRegistry.shared.installCallbacks(
            for: id.uuidString,
            callbacks: WindowRegistry.Callbacks(
                onNewTab: { [weak self] spec in
                    guard let host = self?.tabHost else {
                        return self?.tabStore.addTab(spec: spec) ?? Tab(spec: spec)
                    }
                    return WindowRegistry.shared.entry(hosting: host)?.callbacks?.onNewTab(spec) ?? host.addTab(spec: spec)
                },
                onSwitchTab: { [weak self] _ in
                    self?.window.makeKeyAndOrderFront(nil)
                },
                onCloseTab: { [weak self] _ in
                    self?.close()
                },
                onWillLoad: {}
            )
        )
        window.makeKeyAndOrderFront(nil)
    }

    func close() {
        guard !isClosed else { return }
        window.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard !isClosed else { return }
        isClosed = true
        let restoreFocus = window.isKeyWindow
        window.delegate = nil
        urlObservation = nil
        WindowRegistry.shared.unregister(id: id.uuidString)
        tabStore.closeAll()
        if restoreFocus, openerWindow?.isVisible == true { openerWindow?.makeKeyAndOrderFront(nil) }
        let closeCallback = onClose
        onClose = nil
        closeCallback?()
    }

    private func setWindowTitle(_ address: String) {
        guard let url = URL(string: address), let scheme = url.scheme, let host = url.host,
              scheme == "https" || scheme == "http" else {
            window.title = "Pop-up"
            return
        }
        let port = url.port.map { ":\($0)" } ?? ""
        window.title = "\(scheme)://\(host)\(port)"
    }
}
#endif
