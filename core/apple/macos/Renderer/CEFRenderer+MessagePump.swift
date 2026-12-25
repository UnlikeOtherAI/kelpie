#if !KELPIE_WEBKIT_ONLY
@_implementationOnly import KelpieChromium
import AppKit

extension CEFRenderer {
    /// Initialize CEF on a clean run loop iteration. Must be called before
    /// creating any CEFRenderer instance during a live renderer switch.
    /// Safe to call multiple times — only the first call initializes.
    static func ensureCEFInitialized() {
        guard !cefInitialized else { return }
        CEFBridge.setMessagePumpWorkScheduler { delayMs in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    Self.scheduleMessagePumpWork(delayMs: delayMs)
                }
            }
        }
        let ok = CEFBridge.initializeCEF(userAgent: BrowserUserAgent.activeOverride)
        cefInitialized = ok
        if ok {
            Self.scheduleMessagePumpWork(delayMs: 0)
        } else {
            CEFBridge.setMessagePumpWorkScheduler(nil)
            NSLog("[CEFRenderer] CEF initialization failed")
        }
    }

    static func scheduleMessagePumpWork(delayMs: Int64) {
        guard cefInitialized else { return }
        // Cap delayed work to keep interactive Chromium tabs responsive while
        // letting idle periods (and zero-Chromium-tab sessions) stay quiet.
        let maxDelayMs: Int64 = liveRendererCount > 0 ? 50 : 1000
        let clampedMs = max(Int64(0), min(delayMs, maxDelayMs))
        if isPumpingWork {
            pendingPumpDelayMs = min(pendingPumpDelayMs ?? clampedMs, clampedMs)
            return
        }
        let delay = TimeInterval(clampedMs) / 1000.0
        let deadline = ProcessInfo.processInfo.systemUptime + delay
        if messageLoopTimer != nil, clampedMs > 0, deadline >= scheduledPumpDeadline - 0.002 {
            return
        }
        messageLoopTimer?.invalidate()
        scheduledPumpDeadline = deadline
        let timer = Timer(timeInterval: delay, repeats: false) { _ in
            MainActor.assumeIsolated {
                Self.runMessagePumpWork()
            }
        }
        timer.tolerance = clampedMs > 16 ? 0.004 : 0.0
        RunLoop.main.add(timer, forMode: .common)
        messageLoopTimer = timer
    }

    private static func runMessagePumpWork() {
        messageLoopTimer?.invalidate()
        messageLoopTimer = nil
        scheduledPumpDeadline = .greatestFiniteMagnitude
        guard cefInitialized, !isPumpingWork else { return }
        isPumpingWork = true
        pendingPumpDelayMs = nil
        autoreleasepool {
            CEFBridge.doMessageLoopWork()
        }
        isPumpingWork = false
        if let pendingDelay = pendingPumpDelayMs {
            pendingPumpDelayMs = nil
            Self.scheduleMessagePumpWork(delayMs: pendingDelay)
        } else if liveRendererCount > 0 {
            Self.scheduleMessagePumpWork(delayMs: 16)
        }
    }

    func purgeBackgroundMemory() {
        guard !isActive, !isRetired else { return }
        bridge?.purgeMemory()
    }

    var hasActiveMediaAccess: Bool {
        bridge?.hasActiveMediaAccess() ?? false
    }

    func setBackgroundAgentActive(_ active: Bool) {
        guard isBackgroundAgentActive != active else { return }
        isBackgroundAgentActive = active
        if active {
            bridge?.setHidden(false)
        } else if containerView.isHidden {
            bridge?.setHidden(true)
        }
    }

    private static let mediaPlaybackProbeJS = """
    (() => {
      if (navigator.mediaSession && navigator.mediaSession.playbackState === 'playing') return true;
      const hasPlaying = (root) => {
        if (!root || !root.querySelectorAll) return false;
        const media = root.querySelectorAll('audio,video');
        for (let i = 0; i < media.length; i++) {
          const el = media[i];
          if (!el.paused && !el.ended && el.readyState > 1) return true;
        }
        const nodes = root.querySelectorAll('*');
        const limit = Math.min(nodes.length, 2000);
        for (let i = 0; i < limit; i++) {
          if (nodes[i].shadowRoot && hasPlaying(nodes[i].shadowRoot)) return true;
        }
        return false;
      };
      if (hasPlaying(document)) return true;
      try {
        const frames = document.querySelectorAll('iframe');
        for (let i = 0; i < frames.length; i++) {
          try { if (frames[i].contentDocument && hasPlaying(frames[i].contentDocument)) return true; } catch (_) {}
        }
      } catch (_) {}
      return false;
    })()
    """

    /// Fail-closed check for active audio/video playback or mic/camera capture
    /// before hibernating a background Chromium tab.
    func isMediaPlaying() async -> Bool {
        if hasActiveMediaAccess { return true }
        guard bridge != nil else { return false }
        do {
            let result = try await evaluateBrowserControlJS(Self.mediaPlaybackProbeJS)
            if let flag = result as? Bool { return flag }
            if let number = result as? NSNumber { return number.boolValue }
            return true
        } catch {
            return true
        }
    }
}
#endif
