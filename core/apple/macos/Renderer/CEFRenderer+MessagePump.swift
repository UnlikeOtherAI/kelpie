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
        if isPumpingWork {
            pendingPumpAfterWork = true
            return
        }
        // Cap delayed work to keep interactive Chromium tabs responsive while
        // letting idle periods (and zero-Chromium-tab sessions) stay quiet.
        let maxDelayMs: Int64 = liveRendererCount > 0 ? 50 : 1000
        let clampedMs = max(Int64(0), min(delayMs, maxDelayMs))
        let delay = TimeInterval(clampedMs) / 1000.0
        let deadline = ProcessInfo.processInfo.systemUptime + delay
        if messageLoopTimer != nil, deadline >= scheduledPumpDeadline - 0.002 {
            return
        }
        messageLoopTimer?.invalidate()
        scheduledPumpDeadline = deadline
        let timer = Timer(timeInterval: delay, repeats: false) { _ in
            MainActor.assumeIsolated {
                Self.runMessagePumpWork()
            }
        }
        timer.tolerance = clampedMs > 16 ? 0.005 : 0.0
        RunLoop.main.add(timer, forMode: .common)
        messageLoopTimer = timer
    }

    private static func runMessagePumpWork() {
        messageLoopTimer?.invalidate()
        messageLoopTimer = nil
        scheduledPumpDeadline = .greatestFiniteMagnitude
        guard cefInitialized, !isPumpingWork else { return }
        isPumpingWork = true
        pendingPumpAfterWork = false
        autoreleasepool {
            CEFBridge.doMessageLoopWork()
        }
        isPumpingWork = false
        if pendingPumpAfterWork {
            pendingPumpAfterWork = false
            Self.scheduleMessagePumpWork(delayMs: 0)
        } else if liveRendererCount > 0 {
            Self.scheduleMessagePumpWork(delayMs: 33)
        }
    }
}
#endif
