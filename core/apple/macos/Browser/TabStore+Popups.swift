#if !KELPIE_WEBKIT_ONLY
@_implementationOnly import KelpieChromium
#endif
import AppKit
import Foundation
import WebKit

/// Common lifecycle interface for WebKit and Chromium pop-up windows managed by `TabStore`.
@MainActor
protocol BrowserPopupWindow: AnyObject {
    var id: UUID { get }
    func close()
}

extension TabStore {
    /// Chromium cannot hand its new-window context to a tab, so a clicked
    /// new-window link is replayed as a selected tab for its URL.
    func openChromiumTab(_ url: URL, from opener: Tab) {
        guard !isClosed, opener.engine == .chromium else { return }
        if let host = tabHost {
            host.openChromiumTab(url, from: opener, select: true)
            WindowRegistry.shared.entry(hosting: host)?.window?.makeKeyAndOrderFront(nil)
            return
        }
        openChromiumTab(url, from: opener, select: opener === activeTab)
    }

    private func openChromiumTab(_ url: URL, from opener: Tab, select: Bool) {
        guard !isClosed, opener.engine == .chromium else { return }
        let spec = TabSpec(
            selectOnCreate: select,
            engine: .chromium,
            partition: opener.partition,
            persistent: opener.persistent
        )
        let tab = WindowRegistry.shared.entry(hosting: self)?.callbacks?.onNewTab(spec) ?? addTab(spec: spec)
        if hasActiveAgentLease(opener) {
            markAgentActivity(for: tab)
        }
        tab.isStartPage = false
        let target = renderer(for: tab, restoreIfDormant: false)
        tab.currentURL = url.absoluteString
        target?.load(url: url)
    }

    func openPopup(
        for opener: Tab,
        configuration: WKWebViewConfiguration,
        features: WKWindowFeatures
    ) -> WKWebView {
        let popup = WKPopupWindow(
            opener: opener,
            configuration: configuration,
            features: features,
            tabHost: tabHost ?? self
        )
        let openerID = opener.id
        let popupID = popup.id
        popups[openerID, default: [:]][popupID] = popup
        popup.onClose = { [weak self] in
            self?.popups[openerID]?.removeValue(forKey: popupID)
        }
        popup.show()
        return popup.webView
    }

    #if !KELPIE_WEBKIT_ONLY
    func openChromiumPopup(
        for opener: Tab,
        targetURL: URL?,
        suggestedSize: CGSize
    ) -> CEFBridge? {
        guard !isClosed, opener.engine == .chromium else { return nil }
        let popup = CEFPopupWindow(
            opener: opener,
            targetURL: targetURL,
            suggestedSize: suggestedSize,
            tabHost: tabHost ?? self
        )
        let openerID = opener.id
        let popupID = popup.id
        popups[openerID, default: [:]][popupID] = popup
        popup.onClose = { [weak self] in
            self?.popups[openerID]?.removeValue(forKey: popupID)
        }
        popup.show()
        return popup.popupBridge
    }
    #endif

    func closePopups(for openerID: UUID) {
        guard let children = popups.removeValue(forKey: openerID) else { return }
        for popup in children.values { popup.close() }
    }
}
