#if !KELPIE_WEBKIT_ONLY
@_implementationOnly import KelpieChromium
#endif
import Foundation

@MainActor
extension HandlerContext {
    /// Resolves the per-renderer dialog state for the targeted renderer.
    func dialogState(windowId: String?, tabId: String?) throws -> DialogState? {
        let renderer = try resolveRenderer(windowId: windowId, tabId: tabId)
        if let webKit = renderer as? WKWebViewRenderer {
            return webKit.dialogState
        }
        #if !KELPIE_WEBKIT_ONLY
        if let chromium = renderer as? CEFRenderer {
            return chromium.dialogState
        }
        #endif
        return nil
    }

    /// Most recent main-frame navigation error captured by the targeted renderer.
    func navigationError(windowId: String?, tabId: String?) -> String? {
        guard let renderer = try? resolveRenderer(
            windowId: windowId,
            tabId: tabId,
            restoreIfDormant: false,
            markAgentActivity: false
        ) else { return nil }
        if let webKit = renderer as? WKWebViewRenderer { return webKit.lastNavigationError }
        #if !KELPIE_WEBKIT_ONLY
        if let chromium = renderer as? CEFRenderer { return chromium.lastNavigationError }
        #endif
        return nil
    }

    /// Legacy single-window form of `navigationError(windowId:tabId:)`.
    func navigationError(tabId: String?) -> String? {
        navigationError(windowId: nil, tabId: tabId)
    }

    /// Resolves a renderer and, if it was just materialized from dormancy with
    /// a saved URL, waits for the restored document to finish loading so callers
    /// never observe transient `about:blank` content.
    func resolveReadyRenderer(
        windowId: String? = nil,
        tabId: String?,
        timeout: TimeInterval = 10.0
    ) async throws -> any RendererEngine {
        let target = try resolveRenderer(windowId: windowId, tabId: tabId)
        guard let tab = resolvedTab(windowId: windowId, tabId: tabId), tab.isRestoringFromDormancy else {
            return target
        }
        let deadline = Date().addingTimeInterval(timeout)
        while tab.isRestoringFromDormancy && Date() < deadline {
            try Task.checkCancellation()
            if let remoteDocumentGuard, !remoteDocumentGuard() { throw CancellationError() }
            if let error = navigationError(windowId: windowId, tabId: tabId) {
                tab.isRestoringFromDormancy = false
                throw HandlerError.navigationFailed(error)
            }
            if target.certificateWarning != nil {
                tab.isRestoringFromDormancy = false
                break
            }
            if !target.isLoading, let liveURL = target.currentURL?.absoluteString,
               !liveURL.isEmpty, liveURL != "about:blank" {
                tab.isRestoringFromDormancy = false
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        if tab.isRestoringFromDormancy { tab.isRestoringFromDormancy = false }
        return target
    }

    private func resolvedTab(windowId: String?, tabId: String?) -> Tab? {
        guard let entry = resolveWindow(windowId: windowId, tabId: tabId) else { return nil }
        if let tabId, let uuid = UUID(uuidString: tabId) {
            return entry.tabStore.tabs.first { $0.id == uuid }
        }
        return entry.tabStore.activeTab
    }
}
