import AppKit
import ObjectiveC
import WebKit

struct WKRendererTimeoutError: LocalizedError, Sendable {
    let operation: String

    var errorDescription: String? {
        "\(operation) timed out"
    }
}

struct WKRendererNilResultError: LocalizedError, Sendable {
    let operation: String

    var errorDescription: String? {
        "\(operation) returned no result"
    }
}

final class WKRendererCompletion<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var didResume = false
    private let continuation: CheckedContinuation<T, Error>

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    func resume(with result: Result<T, Error>) {
        lock.lock()
        guard !didResume else {
            lock.unlock()
            return
        }
        didResume = true
        lock.unlock()
        continuation.resume(with: result)
    }
}

/// `WKWebView` subclass that refuses first-responder acquisition while hosted
/// behind the active tab for background agent automation, so in-page `.focus()`
/// or button clicks can never steal AppKit focus from the user's active control.
final class KelpieWebView: WKWebView {
    var suppressesFirstResponder = false

    override var acceptsFirstResponder: Bool {
        suppressesFirstResponder ? false : super.acceptsFirstResponder
    }

    override func becomeFirstResponder() -> Bool {
        suppressesFirstResponder ? false : super.becomeFirstResponder()
    }
}

@MainActor
extension WKWebViewRenderer {
    /// Applies or clears WebKit throttling and focus-isolation settings for
    /// agent-targeted tabs. Every toggle restores cleanly to WebKit defaults
    /// when a tab returns to foreground or its agent lease expires.
    func applyAgentActivityPolicy(backgroundHosted: Bool, agentLeased: Bool) {
        (webView as? KelpieWebView)?.suppressesFirstResponder = backgroundHosted
        #if !KELPIE_WEBKIT_ONLY
        setWebKitBool(webView, selector: "_setShouldSuppressFirstResponderChanges:", value: backgroundHosted)
        setWebKitBool(webView, selector: "_setWindowOcclusionDetectionEnabled:", value: !backgroundHosted)
        let prefs = webView.configuration.preferences
        setWebKitBool(prefs, selector: "_setHiddenPageDOMTimerThrottlingEnabled:", value: !agentLeased)
        setWebKitBool(prefs, selector: "_setHiddenPageDOMTimerThrottlingAutoIncreases:", value: !agentLeased)
        setWebKitBool(prefs, selector: "_setPageVisibilityBasedProcessSuppressionEnabled:", value: !agentLeased)
        #endif
    }

    #if !KELPIE_WEBKIT_ONLY
    private func setWebKitBool(_ target: AnyObject, selector name: String, value: Bool) {
        let sel = NSSelectorFromString(name)
        guard target.responds(to: sel) else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
        let imp = target.method(for: sel)
        unsafeBitCast(imp, to: Setter.self)(target, sel, value)
    }
    #endif
}
