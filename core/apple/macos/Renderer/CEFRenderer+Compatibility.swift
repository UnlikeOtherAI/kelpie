#if !KELPIE_WEBKIT_ONLY
@_implementationOnly import KelpieChromium
import Foundation

extension CEFRenderer {
    /// A hibernated or switched tab gets a new about:blank target. Install its
    /// own snapshot there before allowing the first real navigation.
    func restoreCompatibility(on bridge: CEFBridge) {
        guard let identity = compatibility?.identity else { return }
        restoringCompatibility = true
        bridge.applyCompatibility(identity.overrides) { [weak self, weak bridge] success in
            guard let self, let bridge, self.bridge === bridge, !self.isRetired else { return }
            self.restoringCompatibility = false
            if success {
                self.prepareAttachedSurface()
            } else {
                self.pendingURL = nil
                self.compatibility?.recordChromium(nil)
                self.onStateChange?()
            }
        }
    }

    func applyCompatibility(_ identity: BrowserIdentity?) async -> Bool {
        let deadline = Date().addingTimeInterval(5)
        while (bridge == nil || restoringCompatibility) && !isRetired && Date() < deadline {
            if Task.isCancelled { return false }
            prepareAttachedSurface()
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        guard !isRetired, !restoringCompatibility, !Task.isCancelled, let bridge else { return false }
        let params = identity?.overrides ?? ["userAgent": "", "acceptLanguage": ""]
        return await withCheckedContinuation { continuation in
            bridge.applyCompatibility(params) { [weak self, weak bridge] success in
                continuation.resume(returning: success && bridge != nil && self?.bridge === bridge && self?.isRetired == false)
            }
        }
    }
}
#endif
