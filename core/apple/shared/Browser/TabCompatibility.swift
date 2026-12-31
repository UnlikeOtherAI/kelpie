import Combine
import Foundation
import WebKit

struct BrowserIdentity {
    let profile: [String: Any]
    let overrides: [String: Any]
    let userAgent: String

    init?(_ response: [String: Any]) {
        guard let profile = response["profile"] as? [String: Any],
              let overrides = response["overrides"] as? [String: Any],
              let agent = overrides["userAgent"] as? String, !agent.isEmpty,
              BrowserUserAgent.isValid(agent) else { return nil }
        self.profile = profile
        self.overrides = overrides
        self.userAgent = agent
    }
}

/// A snapshot belongs to exactly one logical tab, even when the renderer sleeps.
@MainActor
final class TabCompatibility: ObservableObject {
    @Published private(set) var identity: BrowserIdentity?
    private weak var webView: WKWebView?
    private var originalUserAgent: String?
    var enabled: Bool { identity != nil }

    func apply(_ next: BrowserIdentity?, to view: WKWebView) {
        if view !== webView {
            webView = view
            originalUserAgent = view.customUserAgent
        }
        view.customUserAgent = next?.userAgent ?? originalUserAgent
        identity = next
        if next == nil { webView = nil }
    }

    func restore(on view: WKWebView) {
        if let identity { apply(identity, to: view) }
    }

    func recordChromium(_ next: BrowserIdentity?) {
        webView = nil
        identity = next
    }

    func status(tabId: String, chromium: Bool) -> [String: Any] {
        guard let identity else { return ["tabId": tabId, "enabled": false, "applied": [String]()] }
        let fields = chromium ? identity.overrides.keys.sorted() : ["userAgent"]
        return ["tabId": tabId, "enabled": true, "applied": fields, "profile": identity.profile]
    }
}
