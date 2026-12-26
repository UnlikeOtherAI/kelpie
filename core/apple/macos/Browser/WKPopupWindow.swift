import AppKit
import Combine
import WebKit

/// A secondary WebKit browsing context tied to its opener, with the actual
/// origin in native window chrome and a tab ID for browser control.
@MainActor
final class WKPopupWindow: NSObject, NSWindowDelegate, BrowserPopupWindow {
    let id = UUID()
    let webView: WKWebView
    var onClose: (() -> Void)?

    private let window: NSWindow
    private let renderer: WKWebViewRenderer
    private let tabStore: TabStore
    private weak var tabHost: TabStore?
    private weak var openerWindow: NSWindow?
    private var urlObservation: AnyCancellable?

    init(opener: Tab, configuration: WKWebViewConfiguration, features: WKWindowFeatures, tabHost: TabStore) {
        let renderer = WKWebViewRenderer(configuration: configuration)
        renderer.keepHTTPNavigationsInBrowser = tabHost.hasActiveAgentLease(opener)
        let spec = TabSpec(
            partition: opener.partition,
            persistent: opener.persistent,
            pageRenderer: renderer,
            isPopup: true,
            openerTabID: opener.id
        )
        let tab = Tab(spec: spec)
        self.renderer = renderer
        self.tabHost = tabHost
        tabStore = TabStore(isolatedTab: tab, tabHost: tabHost)
        webView = renderer.webView

        let parent = opener.webkitRenderer?.webView.window
        openerWindow = parent
        let screen = parent?.screen ?? NSScreen.main
        let available = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 900, height: 750)
        let width = min(max(features.width?.doubleValue ?? 520, 360), available.width)
        let height = min(max(features.height?.doubleValue ?? 680, 360), available.height - 36)
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false,
            screen: screen
        )
        super.init()

        window.title = "Pop-up"
        window.isReleasedWhenClosed = false
        window.setFrameOrigin(NSPoint(x: available.midX - width / 2, y: available.midY - window.frame.height / 2))
        window.contentView = webView
        window.delegate = self
        let openerScriptMessage = opener.webkitRenderer?.onScriptMessage
        renderer.onScriptMessage = { name, body in
            if let openerScriptMessage {
                openerScriptMessage(name, body)
            } else if name == "kelpieNetwork" {
                HandlerContext.recordNetworkScriptMessage(body)
            }
        }
        renderer.onClose = { [weak self] in self?.close() }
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

    func close() { window.close() }

    func windowWillClose(_ notification: Notification) {
        let restoreFocus = window.isKeyWindow
        renderer.onScriptMessage = nil
        renderer.onClose = nil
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
